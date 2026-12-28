//! Voices and styles taught to the speech model, as LoRA files: to a matrix
//! up . down is added, times alpha over the rank. They are added once, while
//! the matrices are loaded; another choice loads the model again.
//!
//! Names as VoxCPM's own trainer writes them (Apache-2.0,
//! scripts/train_voxcpm_finetune.py): the matrix's name, then ".lora_A"
//! [rank][inputs] and ".lora_B" [outputs][rank], in "lora_weights.safetensors",
//! with "lora_config.json" beside it. The strength is not in the file itself:
//! without the other one it is the trainer's usual one, 16 over the rank.
//!
//! And names as PEFT writes them (Apache-2.0, huggingface.co/docs/peft, "PEFT
//! checkpoint format"): "base_model.model." before the matrix's name and
//! ".weight" at the end, in "adapter_model.safetensors" with
//! "adapter_config.json" beside it. So are the adapters of src/train, which
//! also say in the file which model they were taught to: "sbai_model" in its
//! "__metadata__". Two models may have matrices of the same names and sizes.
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
    /// It says itself that it was taught to another model.
    TaughtToOther,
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

    /// The bytes stay as long as this is used. `beside`: lora_config.json,
    /// adapter_config.json or nothing. `model`: what this one is called in
    /// adapters. `known(name)` says whether the model has such a matrix.
    pub fn open(self: *Lora, bytes: []const u8, beside: []const u8, strength: f32, model: []const u8, comptime known: fn ([]const u8) ?[2]u64) Error!void {
        if (self.n == self.files.len) return error.Damaged;
        const f = &self.files[self.n];
        f.strength = strength;
        f.alpha = alphaOf(beside) orelse usual_alpha;
        f.index = safetensors.Index.parse(bytes, &f.storage) catch return error.Damaged;
        if (taughtTo(bytes)) |x| if (!std.mem.eql(u8, x, model)) return error.TaughtToOther;
        var pairs: usize = 0;
        for (f.index.tensors) |*t| {
            const name = std.mem.cutSuffix(u8, t.name, ".lora_A") orelse blk: {
                const inner = std.mem.cutPrefix(u8, t.name, peft) orelse continue;
                if (std.mem.endsWith(u8, inner, ".lora_B.weight")) continue;
                // Whole matrices and the lengths of DoRA are not added here,
                // and without them it would be another adapter.
                break :blk std.mem.cutSuffix(u8, inner, ".lora_A.weight") orelse return error.NotForThis;
            };
            const shape = known(name) orelse return error.NotForThis;
            const parts = (try both(f, name)) orelse return error.Damaged;
            if (parts.down.info.shape[1] != shape[1] or parts.up.info.shape[0] != shape[0]) return error.NotForThis;
            pairs += 1;
        }
        if (pairs == 0) return error.NotForThis;
        self.n += 1;
    }

    /// The model a file was taught to, as it says itself; most do not.
    pub fn taughtTo(bytes: []const u8) ?[]const u8 {
        const file = safetensors.SafetensorsFile.init(bytes.ptr, bytes.len) orelse return null;
        var r = json.Reader.init(file.headerJson());
        if (r.next().kind != .begin_object) return null;
        const about = r.findKey("__metadata__") orelse return null;
        if (about.kind != .begin_object) return null;
        const own = r.findKey("sbai_model") orelse return null;
        return if (own.kind == .string) r.str(own) else null;
    }

    fn alphaOf(text: []const u8) ?f32 {
        if (text.len == 0) return null;
        var r = json.Reader.init(text);
        if (r.next().kind != .begin_object) return null;
        const own = r.findKey("lora_config") orelse return alphaOfPeft(text);
        if (own.kind != .begin_object) return null;
        const alpha = r.findKey("alpha") orelse return null;
        if (alpha.kind != .number) return null;
        const x = std.fmt.parseFloat(f32, r.str(alpha)) catch return null;
        return if (std.math.isFinite(x)) x else null;
    }

    fn alphaOfPeft(text: []const u8) ?f32 {
        const alpha = numberOf(text, "lora_alpha") orelse return null;
        var r = json.Reader.init(text);
        _ = r.next();
        // Then it is over the root of the rank instead of the rank.
        const rooted = r.findKey("use_rslora") orelse return alpha;
        if (!std.mem.eql(u8, r.str(rooted), "true")) return alpha;
        const rank = numberOf(text, "r") orelse return null;
        return alpha * @sqrt(rank);
    }
    fn numberOf(text: []const u8, name: []const u8) ?f32 {
        var r = json.Reader.init(text);
        if (r.next().kind != .begin_object) return null;
        const t = r.findKey(name) orelse return null;
        if (t.kind != .number) return null;
        const x = std.fmt.parseFloat(f32, r.str(t)) catch return null;
        return if (std.math.isFinite(x)) x else null;
    }

    const peft = "base_model.model.";
    fn half(f: *const File, name: []const u8, which: []const u8) ?safetensors.TensorView {
        var buf: [160]u8 = undefined;
        return f.index.view(std.fmt.bufPrint(&buf, "{s}.lora_{s}", .{ name, which }) catch return null) orelse
            f.index.view(std.fmt.bufPrint(&buf, peft ++ "{s}.lora_{s}.weight", .{ name, which }) catch return null);
    }
    const Pair = struct { down: safetensors.TensorView, up: safetensors.TensorView, rank: usize };
    fn both(f: *const File, name: []const u8) Error!?Pair {
        const a = half(f, name, "A") orelse return null;
        const b = half(f, name, "B") orelse return error.Damaged;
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
    // As PEFT says it.
    try std.testing.expectEqual(@as(?f32, 8), Lora.alphaOf("{\"peft_type\":\"LORA\",\"r\":4,\"target_modules\":[\"q_proj\"],\"lora_alpha\":8,\"use_rslora\":false}"));
    try std.testing.expectEqual(@as(?f32, 16), Lora.alphaOf("{\"lora_alpha\":8,\"use_rslora\":true,\"r\":4}"));
}
