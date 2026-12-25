//! The weights of a Moonshine Streaming model: read in place from the
//! published safetensors file (f32), or packed to int8, a quarter of the size.
//!
//! The packed form is one flat block with fixed offsets and no pointers, so it
//! can be saved and mapped in place later: a 64 byte header, then every tensor
//! on a 64 byte boundary in the order of `walk`. A matrix is its row scales
//! (f32) followed by its rows (int8, value = scale * byte); vectors and the front
//! end are f32.
const safetensors = @import("safetensors");
const kernels = @import("kernels.sig");
const Config = @import("config.sig").Config;
const Matrix = kernels.Matrix;
const Parallel = kernels.Parallel;

pub const Error = safetensors.Error || error{ MissingTensor, UnexpectedShape, MisalignedFile, NotFinite, PackedTooSmall, NotPacked, WrongModel };

const magic = "MSHNPK01";
const boundary = 64;

pub fn Weights(comptime cfg: Config) type {
    cfg.check();
    const hidden = cfg.hidden;
    return struct {
        const Self = @This();
        const Vector = [*]const f32;

        pub const EncoderLayer = struct {
            attention_norm: Vector = undefined,
            q: Matrix = .{},
            k: Matrix = .{},
            v: Matrix = .{},
            o: Matrix = .{},
            mlp_norm: Vector = undefined,
            fc1: Matrix = .{},
            fc1_bias: Vector = undefined,
            fc2: Matrix = .{},
            fc2_bias: Vector = undefined,
        };
        pub const DecoderLayer = struct {
            self_norm: Vector = undefined,
            self_q: Matrix = .{},
            self_k: Matrix = .{},
            self_v: Matrix = .{},
            self_o: Matrix = .{},
            cross_norm: Vector = undefined,
            cross_q: Matrix = .{},
            cross_k: Matrix = .{},
            cross_v: Matrix = .{},
            cross_o: Matrix = .{},
            mlp_norm: Vector = undefined,
            fc1: Matrix = .{},
            fc1_bias: Vector = undefined,
            fc2: Matrix = .{},
            fc2_bias: Vector = undefined,
        };

        log_k: Vector = undefined,
        frame: Matrix = .{},
        conv1: Matrix = .{},
        conv1_bias: Vector = undefined,
        conv2: Matrix = .{},
        conv2_bias: Vector = undefined,
        encoder: [cfg.encoder_layers]EncoderLayer = @splat(.{}),
        encoder_norm: Vector = undefined,
        embed: Matrix = .{},
        positions: Matrix = .{},
        decoder: [cfg.decoder_layers]DecoderLayer = @splat(.{}),
        decoder_norm: Vector = undefined,
        output: Matrix = .{},

        /// Bytes of the packed form; its memory is aligned to 64.
        pub const packed_bytes: usize = blk: {
            @setEvalBranchQuota(100_000);
            var size = Sizer{};
            var model = Self{};
            model.walk(&size) catch unreachable;
            break :blk size.at;
        };
        /// Tensors of the file, for the index.
        const tensors = blk: {
            @setEvalBranchQuota(100_000);
            var size = Sizer{};
            var model = Self{};
            model.walk(&size) catch unreachable;
            break :blk size.count;
        };

        /// f32 weights read in place. `file` must stay mapped and unchanged.
        pub fn fromSafetensors(file: []const u8) Error!Self {
            var storage: [tensors + 192]safetensors.TensorInfo = undefined;
            const index = try safetensors.Index.parse(file, &storage);
            var model = Self{};
            var binder = Binder{ .index = &index };
            try model.walk(&binder);
            return model;
        }

        /// Quantizes the published file into `output` (`packed_bytes` long).
        /// The file is not needed afterwards.
        pub fn pack(file: []const u8, output: []align(boundary) u8, parallel: Parallel) Error!void {
            if (output.len < packed_bytes) return error.PackedTooSmall;
            var model = try fromSafetensors(file);
            @memset(output[0..boundary], 0);
            var packer = Packer{ .output = output, .parallel = parallel };
            try model.walk(&packer);
            const shape = header();
            @memcpy(output[0..shape.len], &shape);
        }

        /// A view of the packed form, in place.
        pub fn fromPacked(bytes: []align(boundary) const u8) Error!Self {
            const shape = header();
            if (bytes.len < boundary or !same(bytes[0..magic.len], magic)) return error.NotPacked;
            if (!same(bytes[0..shape.len], &shape)) return error.WrongModel;
            if (bytes.len < packed_bytes) return error.PackedTooSmall;
            var model = Self{};
            var viewer = Viewer{ .bytes = bytes };
            try model.walk(&viewer);
            return model;
        }

        fn header() [magic.len + 8 * 5]u8 {
            var bytes: [magic.len + 8 * 5]u8 = undefined;
            @memcpy(bytes[0..magic.len], magic);
            const fields = [5]u64{ packed_bytes, cfg.hidden, cfg.vocabulary, cfg.positions, cfg.encoder_layers * 256 + cfg.decoder_layers };
            for (fields, 0..) |field, i| for (0..8) |b| {
                bytes[magic.len + i * 8 + b] = @truncate(field >> @intCast(b * 8));
            };
            return bytes;
        }

        /// Every tensor, in the packed order.
        fn walk(self: *Self, visitor: anytype) Error!void {
            const e = "model.encoder.";
            const d = "model.decoder.";
            try visitor.vector(&self.log_k, e ++ "embedder.comp.log_k", 1);
            // The front end stays f32: the convolutions read activations with a few
            // very large values, and int8 there tripled the word errors.
            try visitor.matrix(&self.frame, e ++ "embedder.linear.weight", hidden, cfg.frame, 1, .float);
            try visitor.matrix(&self.conv1, e ++ "embedder.conv1.weight", hidden * 2, hidden, cfg.kernel, .float);
            try visitor.vector(&self.conv1_bias, e ++ "embedder.conv1.bias", hidden * 2);
            try visitor.matrix(&self.conv2, e ++ "embedder.conv2.weight", hidden, hidden * 2, cfg.kernel, .float);
            try visitor.vector(&self.conv2_bias, e ++ "embedder.conv2.bias", hidden);
            inline for (0..cfg.encoder_layers) |i| {
                const layer = &self.encoder[i];
                const name = e ++ "layers." ++ comptime digits(i) ++ ".";
                try visitor.vector(&layer.attention_norm, name ++ "input_layernorm.gamma", hidden);
                try visitor.matrix(&layer.q, name ++ "self_attn.q_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.k, name ++ "self_attn.k_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.v, name ++ "self_attn.v_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.o, name ++ "self_attn.o_proj.weight", hidden, hidden, 1, .small);
                try visitor.vector(&layer.mlp_norm, name ++ "post_attention_layernorm.gamma", hidden);
                try visitor.matrix(&layer.fc1, name ++ "mlp.fc1.weight", cfg.feed_forward, hidden, 1, .small);
                try visitor.vector(&layer.fc1_bias, name ++ "mlp.fc1.bias", cfg.feed_forward);
                try visitor.matrix(&layer.fc2, name ++ "mlp.fc2.weight", hidden, cfg.feed_forward, 1, .small);
                try visitor.vector(&layer.fc2_bias, name ++ "mlp.fc2.bias", hidden);
            }
            try visitor.vector(&self.encoder_norm, e ++ "final_norm.gamma", hidden);
            try visitor.matrix(&self.embed, d ++ "embed_tokens.weight", cfg.vocabulary, hidden, 1, .small);
            try visitor.matrix(&self.positions, d ++ "pos_emb.weight", cfg.positions, hidden, 1, .small);
            inline for (0..cfg.decoder_layers) |i| {
                const layer = &self.decoder[i];
                const name = d ++ "layers." ++ comptime digits(i) ++ ".";
                try visitor.vector(&layer.self_norm, name ++ "input_layernorm.weight", hidden);
                try visitor.matrix(&layer.self_q, name ++ "self_attn.q_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.self_k, name ++ "self_attn.k_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.self_v, name ++ "self_attn.v_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.self_o, name ++ "self_attn.o_proj.weight", hidden, hidden, 1, .small);
                try visitor.vector(&layer.cross_norm, name ++ "post_attention_layernorm.weight", hidden);
                try visitor.matrix(&layer.cross_q, name ++ "encoder_attn.q_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.cross_k, name ++ "encoder_attn.k_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.cross_v, name ++ "encoder_attn.v_proj.weight", hidden, hidden, 1, .small);
                try visitor.matrix(&layer.cross_o, name ++ "encoder_attn.o_proj.weight", hidden, hidden, 1, .small);
                try visitor.vector(&layer.mlp_norm, name ++ "final_layernorm.weight", hidden);
                try visitor.matrix(&layer.fc1, name ++ "mlp.fc1.weight", cfg.feed_forward * 2, hidden, 1, .small);
                try visitor.vector(&layer.fc1_bias, name ++ "mlp.fc1.bias", cfg.feed_forward * 2);
                try visitor.matrix(&layer.fc2, name ++ "mlp.fc2.weight", hidden, cfg.feed_forward, 1, .small);
                try visitor.vector(&layer.fc2_bias, name ++ "mlp.fc2.bias", hidden);
            }
            try visitor.vector(&self.decoder_norm, d ++ "norm.weight", hidden);
            try visitor.matrix(&self.output, "proj_out.weight", cfg.vocabulary, hidden, 1, .small);
        }
    };
}

/// `.small` matrices become int8 when packed, `.float` ones stay f32.
const Kind = enum { small, float };

fn digits(comptime n: usize) []const u8 {
    return if (n < 10) &[1]u8{'0' + n} else &[2]u8{ '0' + n / 10, '0' + n % 10 };
}
fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
fn pad(at: usize) usize {
    return (at + boundary - 1) / boundary * boundary;
}

/// Offsets of one tensor in the packed form.
const Place = struct { scales: usize, data: usize, end: usize };
fn placeVector(at: usize, len: usize) Place {
    return .{ .scales = at, .data = at, .end = pad(at + len * 4) };
}
fn placeMatrix(at: usize, rows: usize, cols: usize, kind: Kind) Place {
    if (kind == .float) return placeVector(at, rows * cols);
    const data = pad(at + rows * 4);
    return .{ .scales = at, .data = data, .end = pad(data + rows * cols) };
}

const Sizer = struct {
    at: usize = boundary,
    count: usize = 0,
    fn vector(self: *Sizer, _: *[*]const f32, comptime _: []const u8, len: usize) Error!void {
        self.at = placeVector(self.at, len).end;
        self.count += 1;
    }
    fn matrix(self: *Sizer, _: *Matrix, comptime _: []const u8, rows: usize, inner: usize, kernel: usize, kind: Kind) Error!void {
        self.at = placeMatrix(self.at, rows, inner * kernel, kind).end;
        self.count += 1;
    }
};

const Binder = struct {
    index: *const safetensors.Index,

    fn bind(self: *Binder, name: []const u8, shape: []const usize) Error![*]const f32 {
        const view = self.index.view(name) orelse return error.MissingTensor;
        if (view.info.dtype != .f32) return error.WrongDtype;
        if (view.info.n_dims != shape.len) return error.UnexpectedShape;
        for (view.info.shape[0..shape.len], shape) |found, wanted| if (found != wanted) return error.UnexpectedShape;
        if (@intFromPtr(view.data.ptr) % 4 != 0) return error.MisalignedFile;
        return @ptrCast(@alignCast(view.data.ptr));
    }
    fn vector(self: *Binder, to: *[*]const f32, comptime name: []const u8, len: usize) Error!void {
        // A lone parameter is saved as a scalar.
        to.* = try self.bind(name, if (len == 1) &.{} else &.{len});
        for (to.*[0..len]) |x| if (!finite(x)) return error.NotFinite;
    }
    fn matrix(self: *Binder, to: *Matrix, comptime name: []const u8, rows: usize, inner: usize, kernel: usize, _: Kind) Error!void {
        const data = try self.bind(name, if (kernel == 1) &.{ rows, inner } else &.{ rows, inner, kernel });
        to.* = .{ .rows = rows, .cols = inner * kernel, .float = data };
    }
};

const Packer = struct {
    output: []align(boundary) u8,
    parallel: Parallel,
    at: usize = boundary,

    fn floats(self: *Packer, at: usize, len: usize) []f32 {
        const bytes: []align(4) u8 = @alignCast(self.output[at..][0 .. len * 4]);
        return @ptrCast(bytes);
    }
    fn vector(self: *Packer, from: *[*]const f32, comptime _: []const u8, len: usize) Error!void {
        const place = placeVector(self.at, len);
        @memset(self.output[place.data..place.end], 0);
        @memcpy(self.floats(place.data, len), from.*[0..len]);
        self.at = place.end;
    }
    fn matrix(self: *Packer, from: *Matrix, comptime _: []const u8, rows: usize, inner: usize, kernel: usize, kind: Kind) Error!void {
        const cols = inner * kernel;
        const place = placeMatrix(self.at, rows, cols, kind);
        self.at = place.end;
        const source = from.float.?;
        if (kind == .float) {
            @memset(self.output[place.data + rows * cols * 4 .. place.end], 0);
            return @memcpy(self.floats(place.data, rows * cols), source[0 .. rows * cols]);
        }
        @memset(self.output[place.scales + rows * 4 .. place.data], 0);
        const scales = self.floats(place.scales, rows);
        const Work = struct {
            source: [*]const f32,
            bytes: [*]i8,
            scales: [*]f32,
            cols: usize,
            pub fn run(work: *const @This(), first: usize, end: usize) void {
                for (first..end) |r| {
                    const row = work.source + r * work.cols;
                    var wrong = false;
                    for (row[0..work.cols]) |x| wrong = wrong or !finite(x);
                    if (wrong) {
                        // Marked, reported below: a worker cannot fail.
                        work.scales[r] = @bitCast(@as(u32, 0x7fc00000));
                    } else work.scales[r] = kernels.quantize(row, work.bytes + r * work.cols, work.cols);
                }
            }
        };
        const work = Work{ .source = source, .bytes = @ptrCast(self.output[place.data..].ptr), .scales = scales.ptr, .cols = cols };
        self.parallel.each(rows, rows * cols, &work);
        for (scales) |x| if (!finite(x)) return error.NotFinite;
    }
};

const Viewer = struct {
    bytes: []align(boundary) const u8,
    at: usize = boundary,

    fn floats(self: *Viewer, at: usize) [*]const f32 {
        return @ptrCast(@alignCast(self.bytes[at..].ptr));
    }
    fn vector(self: *Viewer, to: *[*]const f32, comptime _: []const u8, len: usize) Error!void {
        const place = placeVector(self.at, len);
        to.* = self.floats(place.data);
        self.at = place.end;
    }
    fn matrix(self: *Viewer, to: *Matrix, comptime _: []const u8, rows: usize, inner: usize, kernel: usize, kind: Kind) Error!void {
        const cols = inner * kernel;
        const place = placeMatrix(self.at, rows, cols, kind);
        self.at = place.end;
        to.* = .{ .rows = rows, .cols = cols };
        if (kind == .float) {
            to.float = self.floats(place.data);
        } else {
            to.scales = self.floats(place.scales);
            to.bytes = @ptrCast(self.bytes[place.data..].ptr);
        }
    }
};

fn finite(x: f32) bool {
    return @as(u32, @bitCast(x)) & 0x7f800000 != 0x7f800000;
}
