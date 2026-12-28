//! Makes one output tensor at a time: reads its rows from the source files,
//! adds a LoRA change, reorders heads, and encodes them on several threads.
//! Only a window of rows is in memory, never a whole tensor.
const std = @import("std");
const quantize = @import("quantize.sig");
const catalog = @import("catalog.sig");
const lora = @import("lora.sig");
const partial = @import("partial_file.sig");
const storage = @import("storage.sig");
const threads = @import("worker_thread");
const small = @import("small_formats.sig");
const Type = quantize.Type;

pub const max_threads = 8;
/// Bytes of source rows, and of finished rows, held at a time.
pub const window_bytes = 32 << 20;

/// Heads that are stored group by group and wanted interleaved: from `start`
/// on, position (value, key, d) comes from (key, value, d).
pub const Order = struct {
    start: u64 = 0,
    keys: u64 = 0,
    per_key: u64 = 0,
    head: u64 = 0,
    /// The same reordering again in every run of so many; 0: once over all.
    block: u64 = 0,

    pub fn same(o: *const Order) bool {
        return o.keys <= 1 or o.per_key <= 1;
    }
    pub fn from(o: *const Order, i: u64) u64 {
        if (o.same() or i < o.start) return i;
        const all = i - o.start;
        const j = if (o.block == 0) all else all % o.block;
        const v = j / (o.keys * o.head);
        const k = (j / o.head) % o.keys;
        return o.start + (all - j) + k * (o.per_key * o.head) + v * o.head + j % o.head;
    }
};

/// Rows `first .. first + rows` of a source tensor.
pub const Piece = struct { tensor: u32, first: u64 = 0, rows: u64, order: Order = .{} };
pub const Change = enum { none, plus_one, minus_exp };

pub const Out = struct {
    name: []const u8,
    /// Row length first.
    dims: [4]u64 = @splat(1),
    n_dims: u8,
    pieces: []const Piece = &.{},
    /// A second tensor with the same rows whose columns follow the first's.
    beside: ?u32 = null,
    columns: Order = .{},
    change: Change = .none,
    /// Given numbers instead of source rows.
    values: ?[]const f32 = null,
    /// Given bytes, written as they are.
    given: ?[]const u8 = null,
    /// One half of an adapter for `pieces`.
    half: ?Half = null,
    /// Copied byte for byte: numbers this code does not read.
    raw: bool = false,
    /// A part of a matrix in 8 or 4 bits; the type is not used then.
    packed_as: ?Packed = null,

    pub const Packed = struct {
        row: small.Row,
        part: enum {
            codes,
            scales,
            /// The largest number of each row, for `Converter.largest`.
            largest,
        },
        fn rowBytes(p: *const Packed, wide: u64) u64 {
            return switch (p.part) {
                .codes => p.row.kind.codes().rowBytes(wide),
                .scales => p.row.scaleBytes(@intCast(wide)),
                .largest => 4,
            };
        }
        fn encode(p: *const Packed, x: []const f32, out: []u8) quantize.Error!void {
            switch (p.part) {
                .codes => try p.row.encodeCodes(x, out),
                .scales => try p.row.encodeScales(x, out),
                .largest => std.mem.writeInt(u32, out[0..4], @bitCast(try small.largest(x)), .little),
            }
        }
    };
    pub const Half = enum { a, b };
    pub fn cols(o: *const Out) u64 {
        return o.dims[0];
    }
    pub fn rows(o: *const Out) u64 {
        return o.dims[1] * o.dims[2] * o.dims[3];
    }
    pub fn count(o: *const Out) u64 {
        return o.cols() * o.rows();
    }
};

pub const Error = error{ RowTooLong, SourceTypeUnreadable, Cancelled, ThreadsFailed } || quantize.Error || partial.Error || lora.Error || storage.Error;

pub const Watch = struct {
    context: *anyopaque,
    /// `bytes` more were written; true asks to stop.
    step: *const fn (*anyopaque, u64) bool,
};

pub const Converter = struct {
    base: *catalog.Catalog,
    adapter: ?*lora.Adapter = null,
    tables: *const quantize.Tables,
    n_threads: u32,
    in: []u8,
    out: []u8,
    /// Two rows of numbers per thread.
    rows: [max_threads][]f32 = @splat(&.{}),
    delta_space: []f32 = &.{},
    delta: ?lora.Delta = null,
    delta_of: ?*const lora.Target = null,
    peak: f32 = 0,

    // The window the threads work on.
    next: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u32) = .init(0),
    errors: [max_threads]?Error = @splat(null),
    job: Job = undefined,

    const Job = struct {
        tensor: *const Out,
        type: Type,
        importance: ?[]const f32,
        rows: u64,
        /// Row of the output tensor the window starts at.
        at: u64,
        kinds: [2]Type,
        widths: [2]u64,
        /// Bytes of the two source rows (the second for `beside`).
        in_bytes: [2]usize,
        out_bytes: usize,
        piece: ?Piece,
        piece_at: u64,
        numbers: ?[]const f32,
        delta: ?*const lora.Delta,
    };

    /// `widest` is the longest row of any output or source tensor.
    pub fn init(base: *catalog.Catalog, adapter: ?*lora.Adapter, tables: *const quantize.Tables, n: u32, widest: u64, space: *storage.Storage) Error!Converter {
        var c = Converter{
            .base = base,
            .adapter = adapter,
            .tables = tables,
            .n_threads = std.math.clamp(n, 1, max_threads),
            .in = try space.take(u8, window_bytes),
            .out = try space.take(u8, window_bytes),
        };
        const w = std.math.cast(usize, widest) orelse return error.RowTooLong;
        for (c.rows[0..c.n_threads]) |*r| r.* = try space.take(f32, w * 2);
        if (adapter) |a| c.delta_space = try space.take(f32, a.largest);
        return c;
    }

    fn sourceOf(c: *Converter, tensor: u32) struct { *catalog.Catalog, u32 } {
        if (c.adapter) |a| if (a.replacement(tensor)) |r| return .{ &a.files, r };
        return .{ c.base, tensor };
    }

    /// What changes a row of a tensor.
    fn loadDelta(c: *Converter, tensor: u32, row: u64) Error!?*const lora.Delta {
        const a = c.adapter orelse return null;
        const t = a.targetAt(tensor, row) orelse return null;
        if (c.delta_of != t) {
            c.delta_of = null;
            c.delta = try a.load(t, c.delta_space);
            c.delta_of = t;
        }
        return &c.delta.?;
    }

    /// Writes the whole tensor plus `pad` zero bytes as one section of `file`.
    pub fn write(c: *Converter, t: *const Out, kind: Type, importance: ?[]const f32, file: *partial.Partial, pad: usize, watch: Watch) Error!void {
        return c.writeTo(t, kind, importance, file, pad, watch);
    }
    /// The largest number of a tensor as it will be written, without its sign.
    pub fn largest(c: *Converter, t: *const Out, watch: Watch) Error!f32 {
        var all = t.*;
        all.packed_as = .{ .row = .{ .kind = .fp8 }, .part = .largest };
        c.peak = 0;
        try c.writeTo(&all, .f32, null, null, 0, watch);
        return c.peak;
    }
    /// Without a file the numbers are looked at for `peak`.
    fn writeTo(c: *Converter, t: *const Out, kind: Type, importance: ?[]const f32, file: ?*partial.Partial, pad: usize, watch: Watch) Error!void {
        if (t.given) |bytes| return c.pass(file, bytes, watch);
        if (t.raw) {
            const index = t.pieces[0].tensor;
            const src, const own = c.sourceOf(index);
            const size = src.tensors[own].bytes;
            var at: u64 = 0;
            while (at < size) {
                const part = c.in[0..@intCast(@min(c.in.len, size - at))];
                try src.read(own, at, part);
                try c.pass(file, part, watch);
                at += part.len;
            }
            return;
        }
        const out_row: usize = std.math.cast(usize, if (t.packed_as) |*p| p.rowBytes(t.cols()) else try kind.rowBytes(t.cols())) orelse return error.RowTooLong;
        var job = Job{
            .tensor = t,
            .type = kind,
            .importance = importance,
            .rows = 0,
            .at = 0,
            .kinds = .{ .f32, .f32 },
            .widths = .{ t.cols(), 0 },
            .in_bytes = .{ 0, 0 },
            .out_bytes = out_row,
            .piece = null,
            .piece_at = 0,
            .numbers = t.values,
            .delta = null,
        };
        if (out_row == 0 or out_row > c.out.len) return error.RowTooLong;
        if (t.half) |half| {
            job.numbers = try c.adapter.?.half(half == .a, t, c.delta_space);
            c.delta_of = null;
        }
        if (job.numbers) |numbers| {
            if (numbers.len != t.count()) return error.FileReadFailed;
            while (job.at < t.rows()) {
                job.rows = @min(t.rows() - job.at, c.out.len / out_row);
                try c.encode(job);
                try c.pass(file, c.out[0..@intCast(job.rows * out_row)], watch);
                job.at += job.rows;
            }
        } else for (t.pieces) |piece| {
            const src, const index = c.sourceOf(piece.tensor);
            const s = &src.tensors[index];
            job.kinds[0] = s.type orelse return error.SourceTypeUnreadable;
            job.widths[0] = s.cols();
            job.in_bytes[0] = @intCast(try job.kinds[0].rowBytes(s.cols()));
            job.widths[1] = 0;
            job.in_bytes[1] = 0;
            job.piece = piece;
            if (t.beside) |b| {
                const other = &c.base.tensors[b];
                job.kinds[1] = other.type orelse return error.SourceTypeUnreadable;
                job.widths[1] = other.cols();
                job.in_bytes[1] = @intCast(try job.kinds[1].rowBytes(other.cols()));
            }
            const in_row = job.in_bytes[0] + job.in_bytes[1];
            if (in_row > c.in.len) return error.RowTooLong;
            const plain = t.packed_as == null and kind == job.kinds[0] and t.change == .none and t.columns.same() and t.beside == null and (c.adapter == null or c.adapter.?.target(piece.tensor) == null);
            job.piece_at = 0;
            while (job.piece_at < piece.rows) {
                job.rows = @min(piece.rows - job.piece_at, c.in.len / in_row, c.out.len / out_row);
                if (c.adapter) |a| {
                    // (where rows change places, one target has them all)
                    const row = piece.first + piece.order.from(job.piece_at);
                    if (piece.order.same()) job.rows = @min(job.rows, a.sameRows(piece.tensor, row));
                    job.delta = try c.loadDelta(piece.tensor, row);
                }
                try c.read(src, index, 0, &job);
                if (t.beside) |b| try c.read(c.base, b, job.rows * job.in_bytes[0], &job);
                if (plain) {
                    try c.pass(file, c.in[0..@intCast(job.rows * in_row)], watch);
                } else {
                    try c.encode(job);
                    try c.pass(file, c.out[0..@intCast(job.rows * out_row)], watch);
                }
                job.at += job.rows;
                job.piece_at += job.rows;
            }
        }
        if (job.at != t.rows()) return error.FileReadFailed;
        const zeros: [64]u8 = @splat(0);
        var left = pad;
        while (left > 0) {
            const n = @min(left, zeros.len);
            try file.?.write(zeros[0..n]);
            left -= n;
        }
    }

    fn pass(c: *Converter, file: ?*partial.Partial, bytes: []const u8, watch: Watch) Error!void {
        if (file) |f| try f.write(bytes) else {
            var i: usize = 0;
            while (i < bytes.len) : (i += 4) c.peak = @max(c.peak, @as(f32, @bitCast(std.mem.readInt(u32, bytes[i..][0..4], .little))));
            return if (watch.step(watch.context, 0)) error.Cancelled;
        }
        if (watch.step(watch.context, bytes.len)) return error.Cancelled;
    }

    /// Brings the window's source rows into `in`, joining rows that follow
    /// each other in the file.
    fn read(c: *Converter, src: *catalog.Catalog, index: u32, start: u64, job: *const Job) Error!void {
        const which: usize = if (start == 0) 0 else 1;
        const size = job.in_bytes[which];
        const piece = &job.piece.?;
        var i: u64 = 0;
        while (i < job.rows) {
            const from = piece.first + piece.order.from(job.piece_at + i);
            var n: u64 = 1;
            while (i + n < job.rows and piece.first + piece.order.from(job.piece_at + i + n) == from + n) n += 1;
            try src.read(index, from * size, c.in[@intCast(start + i * size)..][0..@intCast(n * size)]);
            i += n;
        }
    }

    fn encode(c: *Converter, job: Job) Error!void {
        c.job = job;
        c.next.store(0, .release);
        c.failed.store(0, .release);
        c.errors = @splat(null);
        const Slot = struct { c: *Converter, id: usize };
        const entry = struct {
            fn run(raw: ?*anyopaque) void {
                const s: *Slot = @ptrCast(@alignCast(raw.?));
                s.c.work(s.id) catch |err| {
                    s.c.errors[s.id] = err;
                    s.c.failed.store(1, .release);
                };
            }
        }.run;
        // Small windows are done before a thread would have started.
        const n: usize = if (job.rows * job.tensor.cols() < 1 << 16) 1 else @intCast(@min(c.n_threads, job.rows));
        var slots: [max_threads]Slot = undefined;
        var pool: [max_threads]threads.Thread = undefined;
        var started: usize = 1;
        for (slots[0..n], 0..) |*s, i| s.* = .{ .c = c, .id = i };
        while (started < n) : (started += 1) {
            pool[started] = .{};
            pool[started].start(&entry, &slots[started]) catch break;
        }
        entry(&slots[0]);
        for (pool[1..started]) |*t| t.join() catch return error.ThreadsFailed;
        for (c.errors) |e| if (e) |err| return err;
    }

    fn work(c: *Converter, id: usize) Error!void {
        const job = &c.job;
        const t = job.tensor;
        const cols: usize = @intCast(t.cols());
        const x = c.rows[id][0..cols];
        const spare = c.rows[id][cols..][0..cols];
        const grain = @max(1, @min(64, job.rows / (4 * c.n_threads)));
        while (c.failed.load(.acquire) == 0) {
            const first = c.next.fetchAdd(grain, .acq_rel);
            if (first >= job.rows) return;
            for (first..@min(first + grain, job.rows)) |i| {
                var row: []const f32 = undefined;
                if (job.numbers) |numbers| {
                    row = numbers[@intCast((job.at + i) * cols)..][0..cols];
                } else {
                    const w0: usize = @intCast(job.widths[0]);
                    try quantize.decodeRow(job.kinds[0], c.in[@intCast(i * job.in_bytes[0])..][0..job.in_bytes[0]], x[0..w0]);
                    if (job.in_bytes[1] != 0) try quantize.decodeRow(job.kinds[1], c.in[@intCast(job.rows * job.in_bytes[0] + i * job.in_bytes[1])..][0..job.in_bytes[1]], x[w0..]);
                    const p = &job.piece.?;
                    if (job.delta) |d| d.apply(p.first + p.order.from(job.piece_at + i), x);
                    if (!t.columns.same()) {
                        for (spare, 0..) |*o, k| o.* = x[@intCast(t.columns.from(k))];
                        @memcpy(x, spare);
                    }
                    switch (t.change) {
                        .none => {},
                        .plus_one => for (x) |*v| {
                            v.* += 1;
                        },
                        .minus_exp => for (x) |*v| {
                            v.* = -@exp(v.*);
                        },
                    }
                    row = x;
                }
                const importance = if (job.importance) |all| all[@intCast((job.at + i) / t.dims[1] * cols)..][0..cols] else null;
                const to = c.out[@intCast(i * job.out_bytes)..][0..job.out_bytes];
                if (t.packed_as) |*p| try p.encode(row, to) else try quantize.encodeRow(job.type, row, to, importance, c.tables);
            }
        }
    }
};

test "convert: head order" {
    // 2 key heads with 3 value heads each, 1 number per head, after 1 fixed row.
    const o = Order{ .start = 1, .keys = 2, .per_key = 3, .head = 1 };
    const want = [_]u64{ 0, 1, 4, 2, 5, 3, 6 };
    for (want, 0..) |w, i| try std.testing.expectEqual(w, o.from(i));
    try std.testing.expect((Order{ .keys = 4, .per_key = 1, .head = 8 }).same());
    // Two heads of six: the halves of each are interleaved.
    const turned = Order{ .keys = 2, .per_key = 3, .head = 1, .block = 6 };
    for ([_]u64{ 0, 3, 1, 4, 2, 5, 6, 9, 7, 10, 8, 11 }, 0..) |w, i| try std.testing.expectEqual(w, turned.from(i));
}
