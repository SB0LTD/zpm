//! Hearing: recordings become rows of numbers that a chat model reads in the
//! place of words, as Voxtral does. That part of the model comes in a GGUF of
//! its own (mmproj): Whisper's encoder, and two matrices that make one row
//! for the chat model of four of the encoder's.
//!
//! A recording is cut into windows of 30 seconds, the last one filled up with
//! silence. Its samples are kept, and a window is worked out, on the
//! processor, when its rows are read.
const std = @import("std");
const exported = @import("model_export");
const page_region = @import("page_region");
const stt = @import("speech_to_text");
const dense = @import("dense");
const Pool = @import("task_pool").Pool;
const Picture = @import("engine_protocol").Picture;
const Engine = @import("engine.sig").Engine;
const model = @import("model.sig");
const lines = @import("rows.sig");
const pages = @import("pages.sig");
const Matrix = model.Matrix;

const rate = stt.model.RATE;
const window_samples = stt.model.WINDOW_SAMPLES;
const edge = stt.mel.WINDOW / 2;
/// Rows of the encoder for a window, and how many of them make one.
const positions = window_samples / stt.mel.HOP / 2;
const together = 4;
pub const rows_each = positions / together;
/// Recordings known at a time, and minutes of all of them.
pub const most = 32;
pub const most_minutes = 40;
/// Windows whose rows are kept.
const kept_windows = 4;
const layer_parts = 15;

/// Whether a token stands for a row of a recording.
pub fn isSound(token: u32) bool {
    return token >> 31 != 0;
}
/// By what the recording holds: prompts that are compared token by token are
/// then compared in what was heard too, also with those on the disk.
pub fn tokenOf(hash: u64, row: usize) u32 {
    const at: u64 = row;
    return (1 << 31) | @as(u32, @truncate(std.hash.Wyhash.hash(hash, std.mem.asBytes(&at))));
}
/// Voxtral's own form, for files whose template knows nothing of recordings.
pub const template =
    \\{{- bos_token -}}
    \\{%- if messages[0]['role'] == 'system' -%}
    \\{{- '[SYSTEM_PROMPT]' + messages[0]['content'] + '[/SYSTEM_PROMPT]' -}}
    \\{%- set messages = messages[1:] -%}
    \\{%- endif -%}
    \\{%- set ns = namespace(last=-1) -%}
    \\{%- for message in messages -%}
    \\{%- if message['role'] == 'user' -%}{%- set ns.last = loop.index0 -%}{%- endif -%}
    \\{%- endfor -%}
    \\{%- for message in messages -%}
    \\{%- if message['role'] == 'user' -%}
    \\{%- if tools and loop.index0 == ns.last -%}
    \\{{- '[AVAILABLE_TOOLS]' + (tools | tojson) + '[/AVAILABLE_TOOLS]' -}}
    \\{%- endif -%}
    \\{{- '[INST]' + message['content'] + '[/INST]' -}}
    \\{%- elif message['role'] == 'assistant' -%}
    \\{{- message['content'] -}}
    \\{%- if message['tool_calls'] is defined and message['tool_calls'] -%}
    \\{{- '[TOOL_CALLS][' -}}
    \\{%- for call in message['tool_calls'] -%}
    \\{{- {'name': call['function']['name'], 'arguments': call['function']['arguments'], 'id': call['id']} | tojson -}}
    \\{%- if not loop.last -%}{{- ', ' -}}{%- endif -%}
    \\{%- endfor -%}
    \\{{- ']' -}}
    \\{%- endif -%}
    \\{{- eos_token -}}
    \\{%- elif message['role'] == 'tool' -%}
    \\{{- '[TOOL_RESULTS]' -}}
    \\{%- if message['tool_call_id'] is defined -%}{{- message['tool_call_id'] -}}{%- endif -%}
    \\{{- '[TOOL_CONTENT]' + message['content'] + '[/TOOL_RESULTS]' -}}
    \\{%- endif -%}
    \\{%- endfor -%}
;

const Sound = struct {
    hash: u64 = 0,
    /// Its samples among all that are kept.
    at: usize = 0,
    len: usize = 0,
    /// The highest energy anywhere in it, once it was looked for.
    loudest: ?f32 = null,
    needed: bool = false,
    used: u64 = 0,
};
/// A window whose rows are there; `used` 0: none.
const Kept = struct { hash: u64 = 0, index: usize = 0, used: u64 = 0 };

pub const AddError = error{ Unreadable, NotWave, Unsupported, Empty, TooLong, TooMany, NotEnoughMemory };

/// Several megabytes: keep it static. `open` fills all of it.
pub const Ears = struct {
    io: std.Io,
    pool: *Pool,
    m: model.Model,
    space: exported.Storage,
    head: page_region.Region,
    body: page_region.Region,
    work: page_region.Region,
    map: ?std.Io.File.MemoryMap,

    file: stt.File,
    net: stt.Model,
    /// The matrices of the layers as they lie in the file; those that are
    /// packed are opened a layer at a time, into the same place.
    from: []Matrix,
    first_part: usize,
    loaded: usize,
    engine: lines.Engine,
    one: Matrix,
    one_bias: model.Vector,
    two: Matrix,
    two_bias: model.Vector,
    /// Numbers of a row for the chat model.
    width: usize,

    resampler: stt.sound.Resampler,
    stored: []i16,
    stored_len: usize,
    /// In the order of their samples.
    sounds: [most]Sound,
    count: usize,
    clock: u64,
    kept: [kept_windows]Kept,
    samples: [window_samples + 2 * edge]f32,
    mixed: []f32,
    out: []f32,

    /// `width`: of the chat model. Unsupported: `m.why` says why.
    pub fn open(e: *Ears, io: std.Io, path: []const u8, pool: *Pool, width: usize) model.Error!void {
        const m = &e.m;
        e.io = io;
        e.pool = pool;
        e.width = width;
        e.body = .{};
        e.work = .{};
        e.map = null;
        e.count = 0;
        e.clock = 0;
        e.stored_len = 0;
        e.kept = @splat(.{});
        m.why = "";
        m.part_count = 0;
        e.head = page_region.reserve(16 << 20) catch return error.NotEnoughMemory;
        errdefer e.close();
        e.space = .init(e.head.bytes);
        m.space = &e.space;
        e.map = Engine.map(io, path) catch |err| return m.no("{s}", .{if (err == error.FileNotFound) "it is not there" else @errorName(err)});
        // All of it is copied.
        pages.soon(e.map.?.memory);
        try m.add(e.map.?.memory);

        const kind = m.text("clip.projector_type") orelse m.text("clip.audio.projector_type") orelse return m.no("it is not a file for hearing", .{});
        if (!std.mem.eql(u8, kind, "voxtral")) return m.no("it is of the kind \"{s}\", which is not known here", .{kind[0..@min(kind.len, 40)]});
        const wide = m.number("clip.audio.embedding_length") orelse 0;
        const layers = m.number("clip.audio.block_count") orelse 0;
        const heads = m.number("clip.audio.attention.head_count") orelse 0;
        const bands = m.number("clip.audio.num_mel_bins") orelse 0;
        const eps = if (m.key("clip.audio.attention.layer_norm_epsilon")) |k| k.float() orelse 0 else 1e-5;
        if (heads == 0 or heads > 20 or wide != heads * 64 or layers == 0 or layers > 32 or (bands != 80 and bands != 128) or
            (m.number("clip.audio.feed_forward_length") orelse 0) != 4 * wide or
            (m.number("clip.audio.projector.stack_factor") orelse together) != together or @abs(eps - 1e-5) > 1e-8) return m.no("it is of a size that is not known here", .{});
        const middle: usize = @intCast((m.tensor("mm.a.mlp.1.weight") orelse return m.no("mm.a.mlp.1.weight is not in the file", .{})).info.dims[1]);
        if (middle == 0 or middle % 8 != 0 or middle > lines.most_in) return error.Damaged;
        const gives: usize = @intCast((m.tensor("mm.a.mlp.2.weight") orelse return m.no("mm.a.mlp.2.weight is not in the file", .{})).info.dims[1]);
        if (gives != width) return m.no("it belongs to another chat model: its rows have {d} numbers and this model's {d}", .{ gives, width });
        e.one = try m.matrix("mm.a.mlp.1.weight", middle, together * wide);
        e.two = try m.matrix("mm.a.mlp.2.weight", width, middle);
        e.one_bias = try m.maybe("mm.a.mlp.1.bias", middle);
        e.two_bias = try m.maybe("mm.a.mlp.2.bias", width);

        const f = &e.file;
        f.shape = .{ .vocabulary = 0, .audio_context = positions, .state = wide, .heads = heads, .audio_layers = layers, .text_context = 0, .text_layers = 0, .mels = bands };
        f.text_count = 0;
        f.count = 0;
        stt.mel.bands(f.filters[0 .. bands * stt.mel.BINS]);
        for ([_]struct { []const u8, []const u8, usize, usize }{
            .{ "a.conv1d.1.weight", "encoder.conv1.weight", wide * bands, 3 },
            .{ "a.conv1d.1.bias", "encoder.conv1.bias", wide, 1 },
            .{ "a.conv1d.2.weight", "encoder.conv2.weight", wide * wide, 3 },
            .{ "a.conv1d.2.bias", "encoder.conv2.bias", wide, 1 },
            .{ "a.position_embd.weight", "encoder.positional_embedding", positions, wide },
            .{ "a.post_ln.weight", "encoder.ln_post.weight", 1, wide },
            .{ "a.post_ln.bias", "encoder.ln_post.bias", 1, wide },
            // There is no decoder; its last norm is asked for all the same.
            .{ "a.post_ln.weight", "decoder.ln.weight", 1, wide },
            .{ "a.post_ln.bias", "decoder.ln.bias", 1, wide },
        }) |x| {
            const w = try m.matrix(x[0], x[2], x[3]);
            const source = plain(&w) orelse return m.no("{s} is stored as {s}, which is not read here", .{ x[0], w.type.label() });
            e.name(x[1], w.out * w.in, source);
        }
        e.name("decoder.token_embedding.weight", 0, .{ .bytes = "", .kind = .f32 });
        e.name("decoder.positional_embedding", 0, .{ .bytes = "", .kind = .f32 });

        // Room for the packed matrices of one layer, opened.
        var opened = page_region.reserve(13 * wide * wide * 2) catch return error.NotEnoughMemory;
        defer opened.close();
        e.first_part = f.count;
        e.from = e.space.take(Matrix, layers * layer_parts) catch return error.NotEnoughMemory;
        for (0..layers) |i| {
            var used: usize = 0;
            // Rows and numbers of a row, as shares of the width; 0 rows: a
            // list of numbers.
            for ([layer_parts]struct { []const u8, []const u8, usize, usize }{
                .{ "ln1.weight", "attn_ln.weight", 0, 1 },     .{ "ln1.bias", "attn_ln.bias", 0, 1 },
                .{ "attn_q.weight", "attn.query.weight", 1, 1 }, .{ "attn_q.bias", "attn.query.bias", 0, 1 },
                .{ "attn_k.weight", "attn.key.weight", 1, 1 },   .{ "attn_v.weight", "attn.value.weight", 1, 1 },
                .{ "attn_v.bias", "attn.value.bias", 0, 1 },     .{ "attn_out.weight", "attn.out.weight", 1, 1 },
                .{ "attn_out.bias", "attn.out.bias", 0, 1 },     .{ "ln2.weight", "mlp_ln.weight", 0, 1 },
                .{ "ln2.bias", "mlp_ln.bias", 0, 1 },            .{ "ffn_up.weight", "mlp.0.weight", 4, 1 },
                .{ "ffn_up.bias", "mlp.0.bias", 0, 4 },          .{ "ffn_down.weight", "mlp.2.weight", 1, 4 },
                .{ "ffn_down.bias", "mlp.2.bias", 0, 1 },
            }, 0..) |x, k| {
                var b: [64]u8 = undefined;
                const w = try m.matrix(std.fmt.bufPrint(&b, "a.blk.{d}.{s}", .{ i, x[0] }) catch unreachable, @max(1, x[2] * wide), x[3] * wide);
                e.from[i * layer_parts + k] = w;
                const n = w.out * w.in;
                const source: dense.Source = plain(&w) orelse packed_: {
                    defer used += 2 * n;
                    break :packed_ .{ .bytes = opened.bytes[used..][0 .. 2 * n], .kind = .f16 };
                };
                e.name(e.space.print("encoder.blocks.{d}.{s}", .{ i, x[1] }) catch return error.NotEnoughMemory, n, source);
            }
        }
        e.loaded = 0;
        const bytes = e.net.bytesNeeded(f) catch return error.Damaged;
        e.body = page_region.reserve(bytes) catch return error.NotEnoughMemory;
        e.openLayer(0);
        e.net.init(f, @alignCast(e.body.bytes), pool, .{ .context = e, .say = &layerTaken }) catch return error.Damaged;

        const store = most_minutes * 60 * rate;
        const room = lines.Engine.roomFor(rows_each, @max(together * wide, middle));
        e.work = page_region.reserve(store * 2 + 4 * rows_each * (middle + kept_windows * width) + (room + 1) * @sizeOf(lines.Engine.Room) + 256) catch return error.NotEnoughMemory;
        var space: exported.Storage = .init(e.work.bytes);
        e.engine = .{ .pool = pool, .room = space.take(lines.Engine.Room, room) catch unreachable };
        e.mixed = space.take(f32, rows_each * middle) catch unreachable;
        e.out = space.take(f32, kept_windows * rows_each * width) catch unreachable;
        e.stored = space.take(i16, store) catch unreachable;
    }
    pub fn close(e: *Ears) void {
        if (e.map) |*map| map.destroy(e.io);
        e.map = null;
        e.work.close();
        e.body.close();
        e.head.close();
    }
    fn name(e: *Ears, ours: []const u8, elements: usize, source: dense.Source) void {
        e.file.tensors[e.file.count] = .{ .name = ours, .elements = elements, .source = source };
        e.file.count += 1;
    }
    fn plain(w: *const Matrix) ?dense.Source {
        return switch (w.type) {
            .f32 => .{ .bytes = w.bytes, .kind = .f32 },
            .f16 => .{ .bytes = w.bytes, .kind = .f16 },
            else => null,
        };
    }
    /// The network copied a layer; the next one takes its place.
    fn layerTaken(raw: *anyopaque, _: f32) void {
        const e: *Ears = @ptrCast(@alignCast(raw));
        e.loaded += 1;
        if (e.loaded < e.file.shape.audio_layers) e.openLayer(e.loaded);
    }
    fn openLayer(e: *Ears, layer: usize) void {
        for (0..layer_parts) |k| {
            const w = &e.from[layer * layer_parts + k];
            if (plain(w) != null) continue;
            const to: []align(2) u8 = @alignCast(@constCast(e.file.tensors[e.first_part + layer * layer_parts + k].source.bytes));
            const work: Opening = .{ .w = w, .to = std.mem.bytesAsSlice(f16, to) };
            e.pool.each(w.out, &work);
        }
    }
    const Opening = struct {
        w: *const Matrix,
        to: []f16,
        pub fn run(o: *const Opening, r: usize) void {
            var row: [4 * 1280]f32 = undefined;
            const n = o.w.in;
            // The type and the length were checked when it was found.
            exported.quantize.decodeRow(o.w.type, o.w.row(r), row[0..n]) catch unreachable;
            lines.toHalves(row[0..n], o.to[r * n ..].ptr);
        }
    };

    // ── Recordings ──────────────────────────────────────────────────────

    /// Before a request: what is not marked as needed after this may go.
    pub fn begin(e: *Ears) void {
        for (e.sounds[0..e.count]) |*s| s.needed = false;
    }
    pub fn need(e: *Ears, hash: u64) void {
        if (e.find(hash)) |s| s.needed = true;
    }
    fn find(e: *Ears, hash: u64) ?*Sound {
        for (e.sounds[0..e.count]) |*s| if (s.hash == hash) return s;
        return null;
    }

    pub const Known = struct { hash: u64, rows: usize };
    /// Takes a WAVE file in: any rate, all channels as one.
    pub fn add(e: *Ears, source: Picture.Source) AddError!Known {
        switch (source) {
            .path => |path| {
                var map = Engine.map(e.io, path) catch return error.Unreadable;
                defer map.destroy(e.io);
                return e.take(map.memory);
            },
            .data => |data| {
                const decoder = std.base64.standard.Decoder;
                const n = decoder.calcSizeForSlice(data) catch return error.Unreadable;
                if (n == 0) return error.Empty;
                var region = page_region.reserve(n) catch return error.NotEnoughMemory;
                defer region.close();
                decoder.decode(region.bytes[0..n], data) catch return error.Unreadable;
                return e.take(region.bytes[0..n]);
            },
        }
    }
    fn take(e: *Ears, bytes: []const u8) AddError!Known {
        const hash = std.hash.Wyhash.hash(0, bytes);
        e.clock += 1;
        if (e.find(hash)) |s| {
            s.needed = true;
            s.used = e.clock;
            return .{ .hash = hash, .rows = rowsOf(s.len) };
        }
        const from = stt.sound.Source.open(bytes) catch |err| return switch (err) {
            error.NotWave => error.NotWave,
            error.Empty => error.Empty,
            else => error.Unsupported,
        };
        const len = from.samples();
        if (len > e.stored.len) return error.TooLong;
        while (e.count == most or len > e.stored.len - e.stored_len) {
            var old: ?usize = null;
            for (e.sounds[0..e.count], 0..) |*s, i| {
                if (!s.needed and (old == null or s.used < e.sounds[old.?].used)) old = i;
            }
            e.drop(old orelse return if (e.count == most) error.TooMany else error.TooLong);
        }
        const at = e.stored_len;
        e.resampler.init(from);
        var some: [4096]f32 = undefined;
        var done: usize = 0;
        while (done < len) {
            const n: usize = @min(some.len, len - done);
            e.resampler.read(done, some[0..n]);
            for (e.stored[at + done ..][0..n], some[0..n]) |*to, x| to.* = @intFromFloat(std.math.clamp(@round(x * 32768), -32768, 32767));
            done += n;
        }
        e.stored_len += len;
        e.sounds[e.count] = .{ .hash = hash, .at = at, .len = len, .needed = true, .used = e.clock };
        e.count += 1;
        return .{ .hash = hash, .rows = rowsOf(len) };
    }
    fn drop(e: *Ears, i: usize) void {
        const gone = e.sounds[i];
        std.mem.copyForwards(i16, e.stored[gone.at .. e.stored_len - gone.len], e.stored[gone.at + gone.len .. e.stored_len]);
        e.stored_len -= gone.len;
        std.mem.copyForwards(Sound, e.sounds[i .. e.count - 1], e.sounds[i + 1 .. e.count]);
        e.count -= 1;
        for (e.sounds[i..e.count]) |*s| s.at -= gone.len;
    }
    fn windowsOf(len: usize) usize {
        return (len + window_samples - 1) / window_samples;
    }
    pub fn rowsOf(len: usize) usize {
        return windowsOf(len) * rows_each;
    }

    /// The rows of one window of a recording that is needed; they stay until
    /// the next call. `cancel` may add recordings.
    pub fn window(e: *Ears, hash: u64, index: usize, cancel: stt.Cancel) error{Cancelled}![]const f32 {
        const size = rows_each * e.width;
        e.clock += 1;
        var oldest: usize = 0;
        for (&e.kept, 0..) |*k, i| {
            if (k.used != 0 and k.hash == hash and k.index == index) {
                k.used = e.clock;
                return e.out[i * size ..][0..size];
            }
            if (k.used < e.kept[oldest].used) oldest = i;
        }
        const s = e.find(hash).?;
        // As it was taught: held against the loudest place of the whole.
        if (s.loudest == null) {
            var top: f32 = -10;
            for (0..windowsOf(s.len)) |i| top = @max(top, stt.mel.loudest(e.listen(s, i)));
            s.loudest = top;
        }
        stt.mel.normalize(e.listen(s, index), s.loudest);
        e.kept[oldest].used = 0;
        try e.net.understand(cancel);
        const heard = e.net.hidden[0 .. rows_each * e.one.in];
        e.engine.product(&e.one, rows_each, heard, e.one_bias, e.mixed);
        e.pool.each(rows_each, &Bend{ .x = e.mixed, .width = e.one.out });
        const out = e.out[oldest * size ..][0..size];
        e.engine.product(&e.two, rows_each, e.mixed, e.two_bias, out);
        e.kept[oldest] = .{ .hash = hash, .index = index, .used = e.clock };
        return out;
    }
    const Bend = struct {
        x: []f32,
        width: usize,
        pub fn run(b: *const Bend, i: usize) void {
            dense.gelu(b.x[i * b.width ..][0..b.width]);
        }
    };
    fn listen(e: *Ears, s: *const Sound, index: usize) []f32 {
        const all = e.stored[s.at..][0..s.len];
        for (&e.samples, 0..) |*to, i| {
            const at = index * window_samples + i;
            // Before its beginning it is turned round, after its end silent.
            const place = if (at >= edge) at - edge else edge - at;
            to.* = if (place < all.len) @as(f32, @floatFromInt(all[place])) / 32768 else 0;
        }
        return e.net.listen(&e.samples);
    }
};

test "a recording's tokens are its own" {
    try std.testing.expect(isSound(tokenOf(1, 0)) and !isSound((1 << 31) - 1));
    try std.testing.expect(tokenOf(1, 0) != tokenOf(1, 1));
    try std.testing.expect(tokenOf(1, 0) != tokenOf(2, 0));
    try std.testing.expectEqual(tokenOf(9, 374), tokenOf(9, 374));
    try std.testing.expectEqual(375, Ears.rowsOf(1));
    try std.testing.expectEqual(375, Ears.rowsOf(window_samples));
    try std.testing.expectEqual(750, Ears.rowsOf(window_samples + 1));
}

test "the oldest recording that nobody needs makes room" {
    const S = struct {
        var ears: Ears = undefined;
        var stored: [100]i16 = undefined;
        fn wave(out: []u8, n: usize, value: i16) []const u8 {
            const size: u32 = @intCast(2 * n);
            @memcpy(out[0..4], "RIFF");
            std.mem.writeInt(u32, out[4..8], 36 + size, .little);
            @memcpy(out[8..16], "WAVEfmt ");
            std.mem.writeInt(u32, out[16..20], 16, .little);
            std.mem.writeInt(u16, out[20..22], 1, .little);
            std.mem.writeInt(u16, out[22..24], 1, .little);
            std.mem.writeInt(u32, out[24..28], rate, .little);
            std.mem.writeInt(u32, out[28..32], 2 * rate, .little);
            std.mem.writeInt(u16, out[32..34], 2, .little);
            std.mem.writeInt(u16, out[34..36], 16, .little);
            @memcpy(out[36..40], "data");
            std.mem.writeInt(u32, out[40..44], size, .little);
            for (0..n) |i| std.mem.writeInt(i16, out[44 + 2 * i ..][0..2], value, .little);
            return out[0 .. 44 + size];
        }
    };
    const e = &S.ears;
    e.stored = &S.stored;
    e.stored_len = 0;
    e.count = 0;
    e.clock = 0;
    var b: [512]u8 = undefined;
    const a = try e.take(S.wave(&b, 40, 1));
    _ = try e.take(S.wave(&b, 30, -2));
    const c = try e.take(S.wave(&b, 30, 3));
    try std.testing.expectError(error.TooLong, e.take(S.wave(&b, 10, 4)));
    try std.testing.expectError(error.TooLong, e.take(S.wave(&b, 101, 4)));
    try std.testing.expectError(error.NotWave, e.take("no sound at all"));
    e.begin();
    e.need(a.hash);
    e.need(c.hash);
    const d = try e.take(S.wave(&b, 25, 5));
    try std.testing.expectEqual(3, e.count);
    try std.testing.expectEqual(95, e.stored_len);
    for ([_]u64{ a.hash, c.hash, d.hash }, [_]usize{ 40, 30, 25 }, [_]i16{ 1, 3, 5 }) |hash, len, value| {
        const s = e.find(hash).?;
        try std.testing.expectEqual(len, s.len);
        for (e.stored[s.at..][0..s.len]) |x| try std.testing.expectEqual(value, x);
    }
    // The same bytes are the same recording, and take no more room.
    try std.testing.expectEqual(d.hash, (try e.take(S.wave(&b, 25, 5))).hash);
    try std.testing.expectEqual(95, e.stored_len);
}
