//! Voices and styles taught to the speech model, as LoRA files: to a matrix
//! up . down is added, times alpha over the rank. They are added once, while
//! the matrices are loaded; another choice loads the model again.
//!
//! Names as VoxCPM's own trainer writes them (Apache-2.0,
//! scripts/train_voxcpm_finetune.py): the matrix's name, then ".lora_A"
//! [rank][inputs] and ".lora_B" [outputs][rank], in "lora_weights.safetensors",
//! with "lora_config.json" beside it. The strength is not in the file itself:
//! without the other one it is the trainer's usual one, 16 over the rank.
const std = @import("std");
const gen = @import("image_gen");
const safetensors = @import("safetensors");
const json = @import("json_pull");
const Sound = @import("cards.sig").Sound;

pub const max_files = 4;
pub const max_rank = 256;
const usual_alpha = 16;
const max_side = 6144;

pub const Error = gen.nn.Error || error{
    /// No LoRA, or its parts fit no matrix of this model.
    NotForThis,
    /// Broken, or too large.
    Damaged,
};

pub const Lora = struct {
    files: [max_files]File = undefined,
    n: usize = 0,

    const File = struct {
        storage: [1024]safetensors.TensorInfo,
        index: safetensors.Index,
        alpha: f32,
        strength: f32,
    };
    var line: [max_side * max_rank]f32 = undefined;

    /// The bytes stay as long as this is used. `beside`: lora_config.json or
    /// nothing. `known(name)` says whether the model has such a matrix.
    pub fn open(self: *Lora, bytes: []const u8, beside: []const u8, strength: f32, comptime known: fn ([]const u8) ?[2]u64) Error!void {
        if (self.n == self.files.len) return error.Damaged;
        const f = &self.files[self.n];
        f.strength = strength;
        f.alpha = alphaOf(beside) orelse usual_alpha;
        f.index = safetensors.Index.parse(bytes, &f.storage) catch return error.Damaged;
        var pairs: usize = 0;
        for (f.index.tensors) |*t| {
            const name = std.mem.cutSuffix(u8, t.name, ".lora_A") orelse continue;
            const shape = known(name) orelse return error.NotForThis;
            const parts = (try both(f, name)) orelse return error.Damaged;
            if (parts.down.info.shape[1] != shape[1] or parts.up.info.shape[0] != shape[0]) return error.NotForThis;
            pairs += 1;
        }
        if (pairs == 0) return error.NotForThis;
        self.n += 1;
    }

    fn alphaOf(text: []const u8) ?f32 {
        if (text.len == 0) return null;
        var r = json.Reader.init(text);
        if (r.next().kind != .begin_object) return null;
        const own = r.findKey("lora_config") orelse return null;
        if (own.kind != .begin_object) return null;
        const alpha = r.findKey("alpha") orelse return null;
        if (alpha.kind != .number) return null;
        const x = std.fmt.parseFloat(f32, r.str(alpha)) catch return null;
        return if (std.math.isFinite(x)) x else null;
    }

    const Pair = struct { down: safetensors.TensorView, up: safetensors.TensorView, rank: usize };
    fn both(f: *const File, name: []const u8) Error!?Pair {
        var buf: [128]u8 = undefined;
        const a = f.index.view(std.fmt.bufPrint(&buf, "{s}.lora_A", .{name}) catch return null) orelse return null;
        const b = f.index.view(std.fmt.bufPrint(&buf, "{s}.lora_B", .{name}) catch return null) orelse return error.Damaged;
        if (a.info.n_dims != 2 or b.info.n_dims != 2 or a.info.shape[0] != b.info.shape[1]) return error.Damaged;
        const rank = a.info.shape[0];
        if (rank == 0 or rank > max_rank or a.info.shape[1] > max_side or b.info.shape[0] > max_side) return error.Damaged;
        return .{ .down = a, .up = b, .rank = rank };
    }

    pub fn changes(self: *const Lora, name: []const u8) bool {
        for (self.files[0..self.n]) |*f| if ((both(f, name) catch null) != null) return true;
        return false;
    }

    /// w[outputs][inputs] += the files' parts for it, all f32.
    pub fn add(self: *const Lora, s: *const Sound, name: []const u8, w: u64, outputs: u64, inputs: u64) gen.nn.Error!void {
        const d = s.d;
        for (self.files[0..self.n]) |*f| {
            const p = (both(f, name) catch null) orelse continue;
            const mark = d.used;
            defer d.used = mark;
            // Lines of a multiple of 4 numbers, as the products read them.
            const wide = std.mem.alignForward(usize, p.rank, 4);
            const up = try d.take(outputs * wide * 4);
            const down = try d.take(inputs * wide * 4);
            const more = try d.take(outputs * inputs * 4);
            const by = f.strength * f.alpha / @as(f32, @floatFromInt(p.rank));
            try send(s, up, p.up, outputs, p.rank, wide, false, by);
            try send(s, down, p.down, inputs, p.rank, wide, true, 1);
            try s.run(.dot, outputs * inputs, .{
                .p = .{ up, down, more, 0, 0, 0 },
                .n = .{ @intCast(outputs), @intCast(inputs), @intCast(wide), 0, @intCast(wide), @intCast(wide), @intCast(inputs), 0, 0, 0 },
            });
            try s.add(w, more, outputs * inputs);
            try d.breathe();
        }
    }
    fn send(s: *const Sound, to: u64, t: safetensors.TensorView, rows: usize, rank: usize, wide: usize, turned: bool, by: f32) gen.nn.Error!void {
        const out = line[0 .. rows * wide];
        @memset(out, 0);
        for (0..rows) |r| for (0..rank) |k| {
            const x = t.floatAt(if (turned) k * rows + r else r * rank + k) catch return error.WrongModel;
            out[r * wide + k] = x * by;
        };
        return s.send(to, out);
    }
};

test "lora: the strength beside the file" {
    try std.testing.expectEqual(@as(?f32, 32), Lora.alphaOf("{\"base_model\":\"x\",\"lora_config\":{\"r\":16,\"alpha\":32}}"));
    try std.testing.expectEqual(@as(?f32, null), Lora.alphaOf("[]"));
}
