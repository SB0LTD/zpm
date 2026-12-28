//! What a LoRA file, or the files beside it, say about its parts: how strong
//! they are and the words it was taught with.
//!
//! diffusers keeps PEFT's settings in the file, as "lora_adapter_metadata"
//! (loaders/lora_base.py); PEFT keeps them beside it in adapter_config.json;
//! our own trainer puts the strength in the numbers and writes about.json.
//! The words are "modelspec.trigger_phrase" of the ModelSpec standard.
const std = @import("std");
const json = @import("json_pull");

pub const Error = error{ OtherKind, Damaged };

pub const Facts = struct {
    /// The parts' numbers are times this over the rank; null: as they are.
    alpha: ?f32 = null,
    /// Their rank, if it is said.
    rank: ?f32 = null,
    /// Over the rank's root instead.
    root: bool = false,
    /// Alphas of single matrices, a JSON object.
    single: []const u8 = "",
    words: [200]u8 = undefined,
    words_len: usize = 0,

    var text: [256 << 10]u8 = undefined;
    var single_room: [32 << 10]u8 = undefined;

    pub fn trigger(f: *const Facts) []const u8 {
        return f.words[0..f.words_len];
    }

    /// `header`: the file's own. `beside`: adapter_config.json, about.json or
    /// nothing. The alphas of single matrices stay until the next file.
    pub fn read(header: []const u8, beside: []const u8) Error!Facts {
        var f: Facts = .{};
        var r = json.Reader.init(header);
        if (r.next().kind != .begin_object) return error.Damaged;
        if (r.findKey("__metadata__")) |all| if (all.kind == .begin_object) while (true) {
            const key = r.next();
            if (key.kind != .string) break;
            const value = r.next();
            if (value.kind != .string) {
                _ = r.skip(value) orelse return error.Damaged;
                continue;
            }
            const name = r.str(key);
            if (std.mem.eql(u8, name, "modelspec.trigger_phrase")) f.say(r.str(value));
            if (std.mem.eql(u8, name, "lora_adapter_metadata")) {
                const settings = json.unescape(r.str(value), &text) orelse return error.OtherKind;
                try f.take(settings, "transformer.");
                try f.take(settings, "unet.");
            }
        };
        if (beside.len != 0) try f.take(beside, "");
        return f;
    }
    fn say(f: *Facts, raw: []const u8) void {
        const s = json.unescape(raw, &f.words) orelse return;
        f.words_len = s.len;
    }
    fn take(f: *Facts, settings: []const u8, start: []const u8) Error!void {
        var r = json.Reader.init(settings);
        if (r.next().kind != .begin_object) return error.Damaged;
        while (true) {
            const key = r.next();
            if (key.kind != .string) return if (key.kind == .end_object) {} else error.Damaged;
            const value = r.next();
            const raw = r.raw(value) orelse return error.Damaged;
            if (!std.mem.startsWith(u8, r.str(key), start)) continue;
            const name = r.str(key)[start.len..];
            if (std.mem.eql(u8, name, "lora_alpha") and value.kind == .number) {
                const x = std.fmt.parseFloat(f32, raw) catch return error.Damaged;
                if (!std.math.isFinite(x)) return error.Damaged;
                f.alpha = x;
            }
            if (std.mem.eql(u8, name, "use_rslora")) f.root = value.kind == .true_;
            if (std.mem.eql(u8, name, "r") and value.kind == .number) {
                const x = std.fmt.parseFloat(f32, raw) catch return error.Damaged;
                if (x > 0) f.rank = x;
            }
            if (std.mem.eql(u8, name, "alpha_pattern") and value.kind == .begin_object) {
                if (raw.len > single_room.len) return error.OtherKind;
                @memcpy(single_room[0..raw.len], raw);
                f.single = single_room[0..raw.len];
            }
            if (std.mem.eql(u8, name, "trigger") and value.kind == .string) f.say(r.str(value));
        }
    }

    /// The alpha of the matrix `stem`, with points between its parts. PEFT
    /// takes the first name that the matrix's name ends with. The names may
    /// be patterns there; only plain ones are known here.
    pub fn of(f: *const Facts, stem: []const u8) Error!?f32 {
        const usual = f.alpha orelse return null;
        if (f.single.len == 0) return usual;
        var r = json.Reader.init(f.single);
        _ = r.next();
        while (true) {
            const key = r.next();
            if (key.kind != .string) return usual;
            const value = r.next();
            const name = std.mem.trimStart(u8, r.str(key), "^");
            if (value.kind != .number or std.mem.indexOfAny(u8, name, "\\*+?[](){}|$^") != null) return error.OtherKind;
            if (!std.mem.endsWith(u8, stem, name)) continue;
            if (stem.len != name.len and stem[stem.len - name.len - 1] != '.') continue;
            const x = std.fmt.parseFloat(f32, r.str(value)) catch return error.Damaged;
            return if (std.math.isFinite(x)) x else error.Damaged;
        }
    }
};

test "strengths and words of a LoRA's settings" {
    const t = std.testing;
    const header =
        \\{"a.lora_A.weight":{"dtype":"F32","shape":[1,1],"data_offsets":[0,4]},"__metadata__":{"format":"pt",
        \\"modelspec.trigger_phrase":"a \"zorb\"","lora_adapter_metadata":"{\"transformer.r\":16,\"transformer.lora_alpha\": 8,
        \\\"text_encoder.lora_alpha\":3,\"transformer.alpha_pattern\":{\"layers.1.attention.to_q\":4},\"transformer.target_modules\":[\"to_q\"]}"}}
    ;
    const f = try Facts.read(header, "");
    try t.expectEqualStrings("a \"zorb\"", f.trigger());
    try t.expectEqual(@as(?f32, 8), try f.of("layers.0.attention.to_q"));
    try t.expectEqual(@as(?f32, 4), try f.of("layers.1.attention.to_q"));
    try t.expectEqual(@as(?f32, 8), try f.of("layers.11.attention.to_q"));
    try t.expect(!f.root);

    const peft = try Facts.read("{}", "{\"r\":4,\"lora_alpha\":16,\"use_rslora\":true,\"alpha_pattern\":{}}");
    try t.expectEqual(@as(?f32, 16), try peft.of("x"));
    try t.expect(peft.root);
    const own = try Facts.read("{\"__metadata__\":{\"format\":\"pt\"}}", "{\"kind\":\"picture-lora\",\"trigger\":\"zorb\",\"alpha\":8,\"rank\":16}");
    try t.expectEqual(@as(?f32, null), try own.of("x"));
    try t.expectEqualStrings("zorb", own.trigger());
    try t.expectEqual(@as(?f32, 4), peft.rank);
    // The lengths are in the file itself.
    try t.expectEqual(@as(?f32, null), (try Facts.read("{}", "{\"use_dora\":true}")).alpha);
    try t.expectError(error.OtherKind, (try Facts.read("{}", "{\"lora_alpha\":1,\"alpha_pattern\":{\"layers\\\\..*\":2}}")).of("x"));
}
