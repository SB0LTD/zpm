//! The parts of image_check for Stable Diffusion XL, against numbers that
//! tools/sdxlref.py made.
//!
//!   image_check SDXL_FOLDER REFERENCE_FOLDER [--card] sdxl_walk sdxl_text ...
//!
//! sdxl_int8 makes a file of the picture model with INT8 in main memory (3 GB)
//! from the usual one, and compares what it sees with the numbers of that.
//!
//! sdxl_edges needs the net that follows edges beside the model's folder, at
//! ../sdxl-canny-adapter/diffusion_pytorch_model.fp16.safetensors
//!
//! With --card the products are of f16, and the limits are wide; without, all
//! is worked out in f32 as the reference does it. The pictures that sdxl_run
//! makes are written to the reference folder as .ppm files, to look at.
const std = @import("std");
const gen = @import("image_gen");
const main = @import("check.sig");
const sd = gen.sdxl;
const Part = main.Part;
const compare = main.compare;
const reference = main.reference;

const Room = struct {
    var pixels: [sd.pipeline.max_pixels * 3]f32 = undefined;
    var far: [sd.pipeline.max_pixels]u16 = undefined;
    var mask: [256 * 256]u8 = undefined;
    var rgba: [256 * 256 * 4]u8 = undefined;
    var source: [256 * 256 * 3]f32 = undefined;
    var path: [2048]u8 = undefined;
    var time: sd.unet.Time = undefined;
    var label: [sd.text.pooled_wide]f32 = undefined;
    var more: [308 * sd.text.wide]f32 = undefined;
    var header: [1 << 20]u8 = undefined;
    /// Where the scales and the numbers of each tensor go.
    var places: [3400][2]usize = undefined;
};
var line: sd.pipeline.Pipeline = undefined;
const plain_text = "A watercolor of a lighthouse on a cliff at dawn, gulls in the wind";
const long_text = "An old harbour town in autumn, " ++ "red brick houses with slate roofs, wooden boats, ropes and barrels on the quay, " ** 6 ++ "painted in oil";

fn open(folder: []const u8, name: []const u8) !std.Io.File.MemoryMap {
    return gen.mapFile(main.io, try std.fmt.bufPrint(&Room.path, "{s}/{s}", .{ folder, name })) catch |err| {
        std.debug.print("{s}/{s}: {t}\n", .{ folder, name, err });
        return err;
    };
}

pub fn check(part: Part, on_card: bool, models: []const u8, refs: []const u8) !void {
    if (part == .sdxl_walk) return walk(refs);
    var file = try open(models, "sd_xl_base_1.0_0.9vae.safetensors");
    defer file.destroy(main.io);
    var merges = try open(models, "tokenizer/merges.txt");
    defer merges.destroy(main.io);
    const words = try gen.System.take(sd.pipeline.text_bytes);
    defer gen.System.give(words);
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(3 << 30);
    defer if (!on_card) gen.System.give(memory);
    if (on_card) try main.card.open();
    defer if (on_card) main.card.close();
    // The picture model from another file.
    var made: ?[]align(4096) u8 = null;
    defer if (made) |m| gen.System.give(m);
    var second: ?std.Io.File.MemoryMap = null;
    defer if (second) |*m| m.destroy(main.io);
    if (part == .sdxl_int8) made = try int8Of(file.memory) else if (main.other_file.len != 0) second = try open(models, main.other_file);
    const own: []const u8 = if (made) |m| m else if (second) |*m| m.memory else file.memory;
    const others: ?[]const u8 = if (try sd.files.alone(own)) file.memory else null;
    const from = gen.device.now();
    try line.open(.{ .model = own, .others = others, .merges = merges.memory, .size = .{ 256, 256 } }, &main.pool, if (on_card) &main.card else null, memory, .{ .text = words, .pixels = &Room.pixels, .far = &Room.far }, .all);
    defer line.close();
    while (try line.load()) {}
    std.debug.print("  {t}: opened after {d} ms, {d} of 100 matrices stay on the card\n", .{ part, (gen.device.now() - from) / 1_000_000, kept() });
    defer std.debug.print("  {t}: {d} ms, {d} MB\n", .{ part, (gen.device.now() - from) / 1_000_000, line.d.peak >> 20 });
    switch (part) {
        .sdxl_text => try texts(models, refs),
        .sdxl_unet => {
            _ = try line.read(plain_text, .{});
            try noise("unet_0", refs, 601, 32, 40, on_card);
            try noise("unet_1", refs, 33.25, 32, 32, on_card);
        },
        .sdxl_lora => try loras(models, refs, on_card),
        .sdxl_vae => {
            const wide = 40;
            const high = 32;
            const latents = Room.more[0 .. high * wide * 4];
            const picture = try reference(refs, "vae_picture", &main.b_buf);
            line.d.used = line.work;
            try line.parts.vae.encode(&line.d, picture, high, wide, latents);
            const want = try reference(refs, "vae_latents", &main.b_buf);
            compare("sdxl encode", latents, want, if (on_card) 2e-2 else 1e-4);
            @memcpy(latents, want);
            const out = main.a_buf[0 .. high * wide * 64 * 3];
            line.d.used = line.work;
            try line.parts.vae.decode(&line.d, latents, high, wide, out);
            compare("sdxl decode", out, try reference(refs, "vae_pixels", &main.b_buf), if (on_card) 2e-2 else 1e-4);
        },
        .sdxl_run => try pictures(refs, on_card),
        .sdxl_int8 => try eightBits(models, refs, on_card),
        .sdxl_edges => try edges(models, refs, on_card),
        else => unreachable,
    }
}
/// The picture model as ComfyUI's INT8 files have it: matrices of the layers
/// that look with a scale for each row, all else as it was.
fn int8Of(base: []const u8) ![]align(4096) u8 {
    const net = &line.parts.unet;
    try line.parts.open(base, null);
    const list = net.index.tensors;
    const note = "{\"format\": \"int8_tensorwise\"}";
    const Entry = struct {
        w: *std.Io.Writer,
        at: usize = 0,

        /// Gives back where its bytes begin.
        fn add(e: *@This(), stem: []const u8, end: []const u8, kind: []const u8, shape: []const usize, bytes: usize) !usize {
            try e.w.print("{s}\"{s}{s}\":{{\"dtype\":\"{s}\",\"shape\":[", .{ if (e.at == 0) "" else ",", stem, end, kind });
            for (shape, 0..) |n, i| try e.w.print("{s}{d}", .{ if (i == 0) "" else ",", n });
            try e.w.print("],\"data_offsets\":[{d},{d}]}}", .{ e.at, e.at + bytes });
            defer e.at += bytes;
            return e.at;
        }
    };
    const Of = struct {
        fn small(t: anytype) bool {
            return t.n_dims == 2 and std.mem.endsWith(u8, t.name, ".weight") and (std.mem.indexOf(u8, t.name, ".transformer_blocks.") != null or std.mem.indexOf(u8, t.name, ".proj_") != null);
        }
    };
    var w: std.Io.Writer = .fixed(&Room.header);
    var e: Entry = .{ .w = &w };
    try w.writeAll("{");
    // Wide numbers first, so that all lie well.
    for (0..5) |turn| for (list, Room.places[0..list.len]) |*t, *place| {
        const shape = t.shape[0..t.n_dims];
        if (Of.small(t)) {
            const stem = t.name[0 .. t.name.len - "weight".len];
            if (turn == 0) place[0] = try e.add(stem, "weight_scale", "F32", &.{ shape[0], 1 }, shape[0] * 4);
            if (turn == 3) place[1] = try e.add(stem, "weight", "I8", shape, t.size);
            if (turn == 4) _ = try e.add(stem, "comfy_quant", "U8", &.{note.len}, note.len);
        } else if (turn == @as(usize, if (t.dtype.bytes() == 4) 1 else 2)) {
            place[1] = try e.add(t.name, "", switch (t.dtype) {
                .f32 => "F32",
                .f16 => "F16",
                .bf16 => "BF16",
                else => return error.UnknownKind,
            }, shape, t.byte_size);
        }
    };
    try w.writeAll("}");
    while (w.end % 8 != 0) try w.writeAll(" ");
    const start = 8 + w.end;
    const out = try gen.System.take(start + e.at);
    errdefer gen.System.give(out);
    std.mem.writeInt(u64, out[0..8], w.end, .little);
    @memcpy(out[8..start], w.buffered());
    // The notes stand at the end, one after the other.
    var end = out.len;
    for (list) |*t| if (Of.small(t)) {
        end -= note.len;
        @memcpy(out[end..][0..note.len], note);
    };
    const Job = struct {
        out: []u8,
        pub fn run(j: *const @This(), i: usize) void {
            const file = &line.parts.unet;
            const t = &file.index.tensors[i];
            const place = Room.places[i];
            const v = file.index.view(t.name) orelse unreachable;
            if (!Of.small(t)) return @memcpy(j.out[place[1]..][0..v.data.len], v.data);
            const from = file.any(t.name, &.{ t.shape[0], t.shape[1] }) catch unreachable;
            var room: [8192]f32 = undefined;
            const row = room[0..t.shape[1]];
            for (0..t.shape[0]) |r| {
                from.read(r * row.len, row);
                var most: f32 = 0;
                for (row) |x| most = @max(most, @abs(x));
                const scale: f32 = if (most == 0) 1 else most / 127;
                std.mem.writeInt(u32, j.out[place[0] + r * 4 ..][0..4], @bitCast(scale), .little);
                for (j.out[place[1] + r * row.len ..][0..row.len], row) |*to, x| to.* = @bitCast(@as(i8, @intFromFloat(@round(std.math.clamp(x / scale, -127, 127)))));
            }
        }
    };
    main.pool.each(list.len, &Job{ .out = out[start..] });
    std.debug.print("  made a file of {d} MB with INT8\n", .{out.len >> 20});
    return out;
}
/// The limits are those of the card, as the numbers are not the same ones.
fn eightBits(models: []const u8, refs: []const u8, on_card: bool) !void {
    var some: usize = 0;
    for (line.net.slots[0..line.net.slot_count]) |*s| some += @intFromBool(s.m.from.kind == .i8);
    std.debug.print("  {d} of {d} matrices of INT8\n", .{ some, line.net.slot_count });
    if (some == 0) return error.NoneOfInt8;
    _ = try line.read(plain_text, .{});
    try noise("unet_0", refs, 601, 32, 40, true);
    var file = try open(models, "sd_xl_offset_example-lora_1.0.safetensors");
    defer file.destroy(main.io);
    var bad: usize = 0;
    try line.change(&.{file.memory}, &.{""}, &.{0.8}, &bad);
    defer line.change(&.{}, &.{}, &.{}, &bad) catch unreachable;
    while (try line.load()) {}
    _ = try line.read(plain_text, .{});
    try noise("lora_unet", refs, 601, 32, 40, true);
    if (!on_card) return;
    // As if there were room on the card only for the matrices as stored.
    var bytes: u64 = 64 << 20;
    for (line.net.slots[0..line.net.slot_count]) |*s| bytes += if (s.small()) s.m.bytes() else s.unpacked(&line.d);
    line.work = line.net.keep(&line.d, true, line.d.size - (line.net.first - line.d.base) - bytes);
    line.d.used = line.work;
    while (try line.net.load(&line.d, false)) {}
    some = 0;
    for (line.net.slots[0..line.net.slot_count]) |*s| some += @intFromBool(s.as_file and s.ready);
    std.debug.print("  {d} matrices on the card as INT8, in {d} MB\n", .{ some, (line.work - (line.net.first - line.d.base)) >> 20 });
    if (some == 0) return error.NoneOfInt8;
    try noise("lora_unet", refs, 601, 32, 40, true);
}
fn kept() usize {
    var n: usize = 0;
    for (line.net.slots[0..line.net.slot_count]) |*s| n += @intFromBool(s.at != 0);
    return n * 100 / line.net.slot_count;
}

/// Levels and samplers against diffusers' schedulers, for a made-up model
/// that sees sin(3 x + level) as the finished picture. Needs no model file.
fn walk(refs: []const u8) !void {
    for ([_]gen.schedule.Plan.Spread{ .even, .karras, .exponential }) |spread| for ([_]u32{ 8, 30 }) |steps| {
        var name: [64]u8 = undefined;
        var room: [sd.schedule.max_steps + 1]f32 = undefined;
        const levels = sd.schedule.levels(.{ .steps = steps, .spread = spread }, 1, null, &room);
        var file = try std.fmt.bufPrint(&name, "levels_{t}_{d}", .{ spread, steps });
        for (main.a_buf[0..levels.len], levels) |*s, l| s.* = @floatCast(sd.schedule.sigmaOf(l));
        compare(file, main.a_buf[0..levels.len], try reference(refs, file, &main.b_buf), 1e-5);
        if (spread != .even) continue;
        file = try std.fmt.bufPrint(&name, "times_{t}_{d}", .{ spread, steps });
        for (main.a_buf[0..steps], levels[0..steps]) |*t, l| t.* = @floatCast(sd.schedule.timeOf(l));
        compare(file, main.a_buf[0..steps], try reference(refs, file, &main.b_buf), 1e-4);
    };
    var levels: [32]f32 = undefined;
    const way_down = try reference(refs, "walk_levels", &levels);
    for (std.enums.values(gen.pipeline.Sampler)) |sampler| {
        const n = 1024;
        line.high = 16;
        line.wide = 16;
        line.wish = .{ .wide = 128, .high = 128, .sampler = sampler, .seed = 7 };
        line.levels = way_down;
        line.redraws = 0;
        line.known = 0;
        gen.schedule.noise(3, line.x[0..n]);
        var name: [64]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "walk_{t}", .{sampler});
        const want = try reference(refs, file, &main.b_buf);
        for (way_down[0 .. way_down.len - 1], 0..) |level, i| {
            for (line.way[0..n], line.x[0..n]) |*w, x| w.* = (@sin(3 * x + level) - x) / level;
            line.advance(i);
            @memcpy(main.a_buf[i * n ..][0..n], line.x[0..n]);
        }
        compare(file, main.a_buf[0 .. (way_down.len - 1) * n], want, 5e-5);
    }
}

fn oneText(name: []const u8, refs: []const u8, text: []const u8, how: sd.pipeline.Reading, pooled: bool) !void {
    if (try line.read(text, how)) return error.TooLong;
    const n = line.said[0].count * sd.text.wide;
    compare(name, line.encoded[0..n], try reference(refs, name, &main.b_buf), 5e-4);
    if (!pooled) return;
    var room: [64]u8 = undefined;
    const one = try std.fmt.bufPrint(&room, "{s}_one", .{name});
    compare(one, &line.said[0].pooled, try reference(refs, one, &main.b_buf), 5e-4);
}
fn texts(models: []const u8, refs: []const u8) !void {
    try oneText("text_plain", refs, plain_text, .{}, true);
    try oneText("text_skip", refs, plain_text, .{ .skip = 4 }, false);
    try oneText("text_weights", refs, "a (red:1.4) kite over [grey] hills", .{}, true);
    try oneText("text_long", refs, long_text, .{}, true);
    var file = try open(models, "embeddings/prtkl.safetensors");
    defer file.destroy(main.io);
    var taught: [1]sd.words.Taught = undefined;
    try taught[0].open(file.memory, "prtkl");
    try oneText("text_taught", refs, "a photo of prtkl, a ceramic owl", .{ .taught = &taught }, true);
}

/// What the net sees in lines, what the picture model then sees in noise, and
/// a picture on whose first half of the way it counts.
fn edges(models: []const u8, refs: []const u8, loose: bool) !void {
    var file = try open(models, "../sdxl-canny-adapter/diffusion_pytorch_model.fp16.safetensors");
    defer file.destroy(main.io);
    try line.guided(file.memory);
    const strength = 0.8;
    {
        const high = 32;
        const wide = 40;
        const lines = try reference(refs, "edges_picture", &main.b_buf);
        line.extra_bytes = sd.adapter.Adapter.bytesFor(high, wide);
        defer line.extra_bytes = 0;
        line.d.used = line.work;
        const from = gen.device.now();
        const extra = try line.adapter.run(&line.d, lines, high, wide, strength);
        try line.d.breathe();
        std.debug.print("  the lines: {d} ms, {d} MB kept\n", .{ (gen.device.now() - from) / 1_000_000, line.extra_bytes >> 20 });
        var some: usize = 0;
        for (&extra.sheets) |*sheet| if (sheet.*) |s| {
            var room: [16]u8 = undefined;
            const file_name = try std.fmt.bufPrint(&room, "edges_{d}", .{some});
            const got = main.a_buf[0..@intCast(s.numbers)];
            try line.d.get(std.mem.sliceAsBytes(got), s.at);
            compare(file_name, got, try reference(refs, file_name, &main.b_buf), if (loose) 2e-2 else 1e-4);
            some += 1;
        };
        if (some != 4) return error.NotFour;
        _ = try line.read(plain_text, .{});
        // (reading used the same memory)
        line.d.used = line.work;
        const again = try line.adapter.run(&line.d, try reference(refs, "edges_picture", &main.b_buf), high, wide, strength);
        try look("edges_unet", refs, 601, high, wide, loose, &again);
    }
    _ = try line.readLeft("", .{});
    _ = try reference(refs, "edges_square", &Room.source);
    try draw("run_edges", refs, .{ .wide = 256, .high = 256, .seed = 24, .plan = .{ .steps = 4 }, .guidance = .{ .amount = 4 }, .guide = .{ .pixels = &Room.source, .strength = strength, .until = 0.5 } }, true, if (loose) 0.1 else 3e-3);
}

/// What the picture model sees in noise, after `read`.
fn noise(name: []const u8, refs: []const u8, time: f64, high: usize, wide: usize, loose: bool) !void {
    return look(name, refs, time, high, wide, loose, null);
}
fn look(name: []const u8, refs: []const u8, time: f64, high: usize, wide: usize, loose: bool, extra: ?*const sd.unet.Extra) !void {
    const n = high * wide * 4;
    const x = main.a_buf[0..n];
    const out = main.a_buf[n..][0..n];
    gen.schedule.noise(11, x);
    const said = &line.said[0];
    line.net.label(&said.pooled, @intCast(high * 8), @intCast(wide * 8), &Room.label);
    line.net.time(&main.pool, time, &Room.label, &Room.time);
    line.d.used = line.work + line.extra_bytes;
    const from = gen.device.now();
    try line.net.step(&line.d, x, high, wide, &Room.time, said.at, said.count, extra, out);
    std.debug.print("  one look: {d} ms\n", .{(gen.device.now() - from) / 1_000_000});
    compare(name, out, try reference(refs, name, &main.b_buf), if (loose) 0.05 else 1e-3);
}

fn loras(models: []const u8, refs: []const u8, loose: bool) !void {
    var bad: usize = 0;
    // The same changes under the names of two programs.
    for ([_][2][]const u8{ .{ models, "sd_xl_offset_example-lora_1.0.safetensors" }, .{ refs, "offset_other_names.safetensors" } }) |where| {
        var file = try open(where[0], where[1]);
        defer file.destroy(main.io);
        try line.change(&.{file.memory}, &.{""}, &.{0.8}, &bad);
        defer line.change(&.{}, &.{}, &.{}, &bad) catch unreachable;
        const f = &line.net.changes.files[0];
        std.debug.print("  {s}: {d} matrices, {d} of {d} tensors not used\n", .{ where[1], f.used, f.others, f.all });
        while (try line.load()) {}
        _ = try line.read(plain_text, .{});
        try noise("lora_unet", refs, 601, 32, 40, loose);
    }
    {
        var file = try open(refs, "text_lora.safetensors");
        defer file.destroy(main.io);
        try line.change(&.{file.memory}, &.{""}, &.{0.8}, &bad);
        defer line.change(&.{}, &.{}, &.{}, &bad) catch unreachable;
        try oneText("lora_text", refs, plain_text, .{}, true);
    }
    // Without them all is as it was.
    while (try line.load()) {}
    _ = try line.read(plain_text, .{});
    try noise("unet_0", refs, 601, 32, 40, loose);
}

fn draw(name: []const u8, refs: []const u8, wish: gen.pipeline.Wish, want: bool, limit: f64) !void {
    try line.begin(wish);
    const n = line.high * line.wide * 4;
    for (0..line.steps()) |i| {
        try line.step(i);
        if (want) @memcpy(main.a_buf[i * n ..][0..n], line.x[0..n]);
    }
    if (want) compare(name, main.a_buf[0 .. line.steps() * n], try reference(refs, name, &main.b_buf), limit);
    try line.finish(&Room.rgba);
    var out: [16 + 256 * 256 * 3]u8 = undefined;
    const head = "P6 256 256 255\n";
    @memcpy(out[0..head.len], head);
    for (0..256 * 256) |i| out[head.len + i * 3 ..][0..3].* = Room.rgba[i * 4 ..][0..3].*;
    const path = try std.fmt.bufPrint(&Room.path, "{s}/{s}.ppm", .{ refs, name });
    try std.Io.Dir.cwd().writeFile(main.io, .{ .sub_path = path, .data = out[0 .. head.len + 256 * 256 * 3] });
}

fn pictures(refs: []const u8, loose: bool) !void {
    _ = try line.read(plain_text, .{});
    _ = try line.readLeft("", .{});
    // Rounding grows from step to step.
    const limit: f64 = if (loose) 0.1 else 3e-3;
    try draw("run_text", refs, .{ .wide = 256, .high = 256, .seed = 21, .plan = .{ .steps = 4 }, .guidance = .{ .amount = 4 } }, true, limit);
    for (main.a_buf[0 .. 256 * 256 * 3], 0..) |*x, i| x.* = @as(f32, @floatFromInt(Room.rgba[i / 3 * 4 + i % 3])) / 127.5 - 1;
    const pixels = try reference(refs, "run_text_pixels", &main.b_buf);
    for (pixels) |*x| x.* = std.math.clamp(x.*, -1, 1);
    compare("run_text_pixels", main.a_buf[0 .. 256 * 256 * 3], pixels, if (loose) 0.15 else 1.5e-2);

    _ = try reference(refs, "run_source", &Room.source);
    try draw("run_picture", refs, .{ .wide = 256, .high = 256, .seed = 22, .plan = .{ .steps = 8, .spread = .karras }, .sampler = .dpm_2m, .strength = 0.5, .source = &Room.source, .guidance = .{ .amount = 4, .rescale = 0.5 } }, true, limit);

    // A marked place: what is far from it stays as it was, the place changes.
    for (&Room.mask, 0..) |*m, i| m.* = if (i / 256 >= 144 and i % 256 >= 144) 255 else 0;
    try draw("run_marked", refs, .{ .wide = 256, .high = 256, .seed = 23, .plan = .{ .steps = 6 }, .source = &Room.source, .mask = &Room.mask, .guidance = .{ .amount = 4 } }, false, 0);
    var kept_ones: usize = 0;
    var others: usize = 0;
    var changed: f64 = 0;
    for (0..256 * 256) |i| for (0..3) |c| {
        const was: i32 = @intFromFloat(@round((std.math.clamp(Room.source[i * 3 + c], -1, 1) + 1) * 127.5));
        const is: i32 = Room.rgba[i * 4 + c];
        if (i / 256 < 80 and i % 256 < 80) {
            if (was == is) kept_ones += 1 else others += 1;
        }
        if (Room.mask[i] != 0) changed += @abs(@as(f64, @floatFromInt(was - is)));
    };
    const mean = changed / (112 * 112 * 3);
    const good = others == 0 and mean > 2;
    if (!good) main.failed = true;
    std.debug.print("a marked place: {d} numbers far from it the same, {d} not; inside changed by {d:.1} of 255 on average: {s}\n", .{ kept_ones, others, mean, if (good) "ok" else "WRONG" });
}
