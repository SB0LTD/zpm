//! A Whisper model file in whisper.cpp's format ("ggml", f32 or f16): sizes,
//! mel filters, the texts of the tokens and the tensors, all read in place.
const std = @import("std");
const dense = @import("dense");
const BINS = @import("mel.sig").BINS;

pub const Error = error{ BadModel, UnsupportedModel };

pub const max_vocabulary = 51_866;
const max_tensors = 1536;

pub const Shape = struct {
    vocabulary: usize,
    audio_context: usize,
    state: usize,
    heads: usize,
    audio_layers: usize,
    text_context: usize,
    text_layers: usize,
    mels: usize,
};

const Tensor = struct { name: []const u8, elements: usize, source: dense.Source };

/// About 600 KB: keep it static.
pub const File = struct {
    shape: Shape,
    filters: [128 * BINS]f32,
    texts: [max_vocabulary][]const u8,
    /// Tokens that have a text; the marks come after them.
    text_count: usize,
    tensors: [max_tensors]Tensor,
    count: usize,

    pub fn open(self: *File, bytes: []const u8) Error!void {
        var r: Reader = .{ .bytes = bytes };
        if (try r.int() != 0x67676d6c) return error.BadModel;
        var numbers: [11]usize = undefined;
        for (&numbers) |*n| n.* = try r.int();
        // Order: vocabulary, audio context, state, heads, layers, text
        // context, state, heads, layers, mels, kind of numbers.
        self.shape = .{
            .vocabulary = numbers[0],
            .audio_context = numbers[1],
            .state = numbers[2],
            .heads = numbers[3],
            .audio_layers = numbers[4],
            .text_context = numbers[5],
            .text_layers = numbers[8],
            .mels = numbers[9],
        };
        const s = self.shape;
        if (s.vocabulary < 51_864 or s.vocabulary > max_vocabulary or s.audio_context != 1500 or s.text_context != 448 or
            s.state < 128 or s.state > 1280 or s.heads == 0 or s.state != s.heads * 64 or numbers[6] != s.state or numbers[7] != s.heads or
            s.audio_layers == 0 or s.audio_layers > 32 or s.text_layers == 0 or s.text_layers > 32 or (s.mels != 80 and s.mels != 128)) return error.UnsupportedModel;
        // Quantized files have other kinds.
        if (numbers[10] > 1) return error.UnsupportedModel;

        if (try r.int() != s.mels or try r.int() != BINS) return error.BadModel;
        const filters: dense.Source = .{ .bytes = try r.take(s.mels * BINS * 4), .kind = .f32 };
        filters.copy(0, self.filters[0 .. s.mels * BINS]);

        self.text_count = try r.int();
        if (self.text_count > s.vocabulary) return error.BadModel;
        @memset(&self.texts, "");
        for (self.texts[0..self.text_count]) |*text| text.* = try r.take(try r.int());

        self.count = 0;
        while (r.at < bytes.len) {
            if (self.count == max_tensors) return error.UnsupportedModel;
            const dimensions = try r.int();
            const name = try r.int();
            const kind = try r.int();
            if (dimensions > 4 or kind > 1) return error.UnsupportedModel;
            var elements: usize = 1;
            for (0..dimensions) |_| elements = std.math.mul(usize, elements, try r.int()) catch return error.BadModel;
            const width: usize = if (kind == 0) 4 else 2;
            self.tensors[self.count] = .{
                .name = try r.take(name),
                .elements = elements,
                .source = .{ .bytes = try r.take(std.math.mul(usize, elements, width) catch return error.BadModel), .kind = if (kind == 0) .f32 else .f16 },
            };
            self.count += 1;
        }
    }

    pub fn find(self: *const File, name: []const u8, elements: usize) Error!dense.Source {
        for (self.tensors[0..self.count]) |*t| if (std.mem.eql(u8, t.name, name)) {
            return if (t.elements == elements) t.source else error.BadModel;
        };
        return error.BadModel;
    }
};

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.bytes.len - self.at) return error.BadModel;
        defer self.at += n;
        return self.bytes[self.at..][0..n];
    }
    fn int(self: *Reader) Error!usize {
        const x = std.mem.readInt(i32, (try self.take(4))[0..4], .little);
        return std.math.cast(usize, x) orelse error.BadModel;
    }
};
