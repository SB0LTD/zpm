//! Compares each part of the speech with intensity with numbers that
//! tools/speech_reference.py made from the same files:
//!
//!   speech_check MODEL_FOLDER REFERENCE_FOLDER [--card] [--many] [part ...]
//!
//! --many: the network for 23 languages, whose reference is another folder.
//! The part "letters" alone needs no network: it opens the letter tables only
//! and takes a second (speech_reference.py --many --letters makes what it
//! compares with, a sentence for each language).
//! Without --card the processor does all the work. Prints a line for each
//! result, and PASS or FAIL at the end; a part that compared nothing is a
//! failure. The last part, "say", needs no reference: a sentence is spoken
//! twice with the same seed, with --many also one in Hebrew, German and
//! Japanese, and as REFERENCE_FOLDER/said.f32 (said_he.f32 ...) they can be
//! heard (24 kHz, one channel, numbers of 32 bits).
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const speech = sound.speech;
const ears = speech.converter.ears;
const teller = speech.teller;

const Part = enum { hear, know, letters, own, tell, say };

const most = 1 << 20;
const Static = struct {
    var speaker: speech.Speech = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [2][most]f32 = undefined;
    var ids: [teller.max_text]u16 = undefined;
    var voice: speech.Voice = undefined;
    var texts: [16 << 10]u8 = undefined;
    var said: [2][speech.max_samples]f32 = undefined;
};
var io: std.Io = undefined;
var failed = false;
/// Comparisons made.
var compared: usize = 0;
var folder: []const u8 = "";
var many = false;

const few_words = "tokenizer.json";
const many_words = "grapheme_mtl_merged_expanded_v1.json";
const chinese_keys = "Cangjie5_TC.json";

fn pathOf(name: []const u8, out: *[1200]u8) ![]const u8 {
    return std.fmt.bufPrint(out, "{s}/{s}", .{ folder, name });
}
fn reference(name: []const u8, out: []f32) ![]f32 {
    var room: [1200]u8 = undefined;
    var full: [200]u8 = undefined;
    const path = try pathOf(try std.fmt.bufPrint(&full, "{s}.f32", .{name}), &room);
    const bytes = std.Io.Dir.cwd().readFile(io, path, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ path, err });
        return err;
    };
    if (bytes.len == 0 or bytes.len == out.len * 4) {
        std.debug.print("the reference {s} is empty or too long\n", .{path});
        return error.BadReference;
    }
    return out[0 .. bytes.len / 4];
}
fn numbers(name: []const u8, out: []u16) ![]u16 {
    const x = try reference(name, &Static.in[1]);
    if (x.len > out.len) return error.BadReference;
    for (x, out[0..x.len]) |v, *y| y.* = @intFromFloat(v);
    return out[0..x.len];
}
/// The length of the difference as a part of the length of the reference.
fn compare(name: []const u8, got: []const f32, limit: f64) !void {
    const want = try reference(name, &Static.want);
    compared += 1;
    if (got.len != want.len) {
        std.debug.print("{s}: {d} numbers, {d} expected\n", .{ name, got.len, want.len });
        failed = true;
        return;
    }
    var off: f64 = 0;
    var whole: f64 = 0;
    for (got, want) |g, w| {
        off += (@as(f64, g) - w) * (@as(f64, g) - w);
        whole += @as(f64, w) * w;
    }
    const part = @sqrt(off / @max(whole, 1e-30));
    // (written so that what is no number fails; a reference of zeros says
    // nothing)
    const good = part <= limit and whole > 0;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var count: usize = 0;
    var folders: [2][]const u8 = undefined;
    var wanted: std.EnumSet(Part) = .empty;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (std.mem.eql(u8, arg, "--many")) {
            many = true;
        } else if (count < 2) {
            if (arg.len > Static.folders[0].len) return error.PathTooLong;
            @memcpy(Static.folders[count][0..arg.len], arg);
            folders[count] = Static.folders[count][0..arg.len];
            count += 1;
        } else wanted.insert(std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart);
    }
    if (count < 2) return error.MissingFolders;
    folder = folders[1];
    const s = &Static.speaker;
    if (wanted.count() == 1 and wanted.contains(.letters)) {
        s.letters.open(try map(folders[0], if (many) many_words else few_words)) catch |err| return trouble(err);
        if (many) s.letters.openChinese(try map(folders[0], chinese_keys)) catch |err| return trouble(err);
        check(s, folders[0], .letters) catch |err| return trouble(err);
        if (compared == 0) failed = true;
        std.debug.print("{s}: {d} comparisons\n", .{ if (failed) "FAIL" else "PASS", compared });
        return @intFromBool(failed);
    }
    try Static.pool.start(12);
    defer Static.pool.stop();
    var second = false;
    const network = if (many) map(folders[0], "t3_mtl23ls_v3.safetensors") catch again: {
        second = true;
        break :again try map(folders[0], "t3_mtl23ls_v2.safetensors");
    } else try map(folders[0], "t3_cfg.safetensors");
    s.read(.{
        .painter = try map(folders[0], "s3gen.safetensors"),
        .impression = try map(folders[0], "ve.safetensors"),
        .teller = network,
        .second = second,
        .letters = try map(folders[0], if (many) many_words else few_words),
        .chinese = if (many) try map(folders[0], chinese_keys) else "",
    }) catch |err| return trouble(err);
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    const need = s.need(&Static.pool, on_card) catch |err| return trouble(err);
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(@intCast(need));
    const from = gen.device.now();
    s.begin(&Static.pool, if (on_card) &Static.card else null, memory, null, .{}) catch |err| return trouble(err);
    defer s.end();
    const d = &s.maker.device;
    const stays = d.used;
    std.debug.print("loaded in {d} ms: {d} MB of weights and store, {d} MB set aside\n", .{ (gen.device.now() - from) / 1_000_000, stays >> 20, need >> 20 });
    d.peak = stays;
    for (std.enums.values(Part)) |part| {
        if (wanted.count() != 0 and !wanted.contains(part)) continue;
        if (part == .say and !on_card and wanted.count() == 0) {
            std.debug.print("  say: left out, it takes many minutes on the processor; name it to have it\n", .{});
            continue;
        }
        const start = gen.device.now();
        const before = compared;
        check(s, folders[0], part) catch |err| return trouble(err);
        if (compared == before) {
            failed = true;
            std.debug.print("{t}: nothing was compared: WRONG\n", .{part});
        }
        if (d.used != stays) {
            failed = true;
            std.debug.print("{t}: memory was not given back: WRONG\n", .{part});
        }
        std.debug.print("  {t}: {d} ms\n", .{ part, (gen.device.now() - start) / 1_000_000 });
    }
    if (compared == 0) failed = true;
    std.debug.print("{s}: {d} comparisons; at most {d} MB in use beside what stays\n", .{ if (failed) "FAIL" else "PASS", compared, (d.peak - stays) >> 20 });
    return @intFromBool(failed);
}
fn map(model: []const u8, name: []const u8) ![]const u8 {
    var path: [1200]u8 = undefined;
    const full = try std.fmt.bufPrint(&path, "{s}/{s}", .{ model, name });
    const m = gen.mapFile(io, full) catch |err| {
        std.debug.print("{s}: {t}\n", .{ full, err });
        return err;
    };
    return m.memory;
}
fn trouble(err: anyerror) anyerror {
    var room: [1400]u8 = undefined;
    std.debug.print("{t}: {s} {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
    if (Static.card.context != null) std.debug.print("{s}\n", .{Static.card.trouble(&room)});
    return err;
}

fn check(s: *speech.Speech, model: []const u8, part: Part) !void {
    const pool = &Static.pool;
    switch (part) {
        .hear => {
            const low = try reference("in_low", &Static.in[0]);
            var who: [speech.impression.values]f32 = undefined;
            s.impression.of(pool, low, &who);
            try compare("impression", &who, 2e-3);
            const rows = try reference("impression_rows", &Static.in[0]);
            s.impression.know(pool, rows, &who);
            try compare("impression", &who, 1e-3);
        },
        .know => {
            // All of it on the processor, in 32 bits.
            const who = try reference("impression", &Static.in[0]);
            if (who.len != speech.impression.values) return error.BadReference;
            const said = try numbers("in_said", Static.ids[0..teller.max_prompt]);
            try s.teller.know(pool, who[0..speech.impression.values], said, &Static.voice.told);
            try compare("known", &Static.voice.told.rows, 1e-3);
        },
        .letters => {
            var room: [1200]u8 = undefined;
            const all = try std.Io.Dir.cwd().readFile(io, try pathOf("in_texts.txt", &room), &Static.texts);
            var each = std.mem.tokenizeScalar(u8, all, '\n');
            var i: usize = 0;
            var met: [speech.letters.languages.len]bool = @splat(false);
            while (each.next()) |line| : (i += 1) {
                const cut = std.mem.indexOfScalar(u8, line, '|') orelse return error.BadReference;
                for (speech.letters.languages, &met) |l, *m| m.* = m.* or std.mem.eql(u8, l.code, line[0..cut]);
                const ids = try s.letters.encode(line[cut + 1 ..], line[0..cut], &Static.ids);
                var name: [32]u8 = undefined;
                const want = try reference(try std.fmt.bufPrint(&name, "letters_{d}", .{i}), &Static.want);
                var same: usize = 0;
                for (0..@min(ids.len, want.len)) |k| {
                    if (@as(f32, @floatFromInt(ids[k])) != want[k]) break;
                    same += 1;
                }
                const good = same == want.len and ids.len == want.len;
                compared += 1;
                if (!good) failed = true;
                std.debug.print("letters {s}: {d} of {d}, the first {d} the same: {s}\n", .{ line[0..cut], ids.len, want.len, same, if (good) "ok" else "WRONG" });
            }
            if (many) for (speech.letters.languages, met) |l, m| if (!m) {
                failed = true;
                std.debug.print("letters {s}: there is no sentence in {s}: WRONG\n", .{ l.code, l.name });
            };
        },
        .own => {
            try s.own(try map(model, "conds.pt"), &Static.voice);
            try compare("own_known", &Static.voice.told.rows, 1e-3);
        },
        .tell => {
            try s.own(try map(model, "conds.pt"), &Static.voice);
            // The names of a language's files begin with it.
            const none = [_][]const u8{""};
            const three = [_][]const u8{ "he_", "de_", "ja_" };
            for (if (many) @as([]const []const u8, &three) else &none) |own| try tellOne(s, own);
        },
        .say => {
            try s.own(try map(model, "conds.pt"), &Static.voice);
            const text = "The river was quiet that morning, and nobody spoke.";
            var made: [2]speech.Speech.Said = undefined;
            for (&made, &Static.said) |*m, *room| {
                const from = gen.device.now();
                m.* = try s.say(&Static.voice, text, if (many) "en" else "", &.{ .seed = 11 }, null, room);
                std.debug.print("said {d:.2} s of sound in {d} ms\n", .{ @as(f64, @floatFromInt(m.sound.len)) / speech.rate, (gen.device.now() - from) / 1_000_000 });
            }
            const seconds = @as(f64, @floatFromInt(made[0].sound.len)) / speech.rate;
            compared += 1;
            var loud: f64 = 0;
            for (made[0].sound) |x| loud += @as(f64, x) * x;
            loud = @sqrt(loud / @as(f64, @floatFromInt(@max(1, made[0].sound.len))));
            const good = !made[0].endless and seconds > 1.5 and seconds < 8 and loud > 0.005 and loud < 0.5 and made[0].sound.len == made[1].sound.len;
            if (!good) failed = true;
            std.debug.print("said: {d:.2} s, loudness {d:.3}, the second time as long: {}: {s}\n", .{ seconds, loud, made[0].sound.len == made[1].sound.len, if (good) "ok" else "WRONG" });
            try keep("said.f32", made[0].sound);
            // How it sounds only a listener can tell; that each comes to its
            // end, and by itself, is what is looked at here.
            if (many) for ([_][3][]const u8{
                .{ "he", "\u{5e9}\u{5b8}\u{5c1}\u{5dc}\u{5d5}\u{5b9}\u{5dd} \u{5dc}\u{5b0}\u{5db}\u{5bb}\u{5dc}\u{5bc}\u{5b8}\u{5dd}, \u{5d4}\u{5b7}\u{5d9}\u{5bc}\u{5d5}\u{5b9}\u{5dd} \u{5d9}\u{5d5}\u{5b9}\u{5dd} \u{5d9}\u{5b8}\u{5e4}\u{5b6}\u{5d4}.", "said_he.f32" },
                .{ "de", "Guten Morgen, heute ist ein sch\u{f6}ner Tag.", "said_de.f32" },
                .{ "ja", "\u{3053}\u{3093}\u{306b}\u{3061}\u{306f}\u{3001}\u{304d}\u{3087}\u{3046}\u{306f} \u{3044}\u{3044} \u{3066}\u{3093}\u{304d}\u{3067}\u{3059}\u{3002}", "said_ja.f32" },
            }) |x| {
                // Without guidance: the voice is an English one, and its
                // accent is not to come along.
                const one = try s.say(&Static.voice, x[1], x[0], &.{ .seed = 11, .guidance = 0 }, null, &Static.said[1]);
                const length = @as(f64, @floatFromInt(one.sound.len)) / speech.rate;
                const fine = !one.endless and length > 1 and length < 9;
                compared += 1;
                if (!fine) failed = true;
                std.debug.print("said in {s}: {d:.2} s, to its end: {}: {s}\n", .{ x[0], length, !one.endless, if (fine) "ok" else "WRONG" });
                try keep(x[2], one.sound);
            };
        },
    }
}
fn keep(name: []const u8, x: []const f32) !void {
    var room: [1200]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, try pathOf(name, &room), .{});
    defer file.close(io);
    try file.writePositionalAll(io, std.mem.sliceAsBytes(x), 0);
}
/// The network, number by number, for the text of the files `own`...
fn tellOne(s: *speech.Speech, own: []const u8) !void {
    var room: [32]u8 = undefined;
    const ids = try numbers(try std.fmt.bufPrint(&room, "{s}in_ids", .{own}), &Static.ids);
    const h = &s.maker.hand;
    const t = &s.teller;
    // The weights are shortened to bf16 on the processor, too.
    const limit = 3e-2;
    const guidance = 0.5;
    var name: [32]u8 = undefined;
    const with = try std.fmt.bufPrint(&room, "{s}line_text", .{own});
    // One line alone, as without guidance.
    try t.begin(h, &Static.voice.told, 0.7, ids, false);
    try t.ask(h, 0);
    try compare(with, &t.logits[0], limit);
    try t.begin(h, &Static.voice.told, 0.7, ids, true);
    try t.ask(h, 0);
    try compare(with, &t.logits[0], limit);
    try compare(try std.fmt.bufPrint(&name, "{s}line_none", .{own}), &t.logits[1], limit);
    var follows: [32]u16 = undefined;
    const after = try numbers("in_follows", &follows);
    for (0..after.len + 1) |i| {
        try t.ask(h, guidance);
        try compare(try std.fmt.bufPrint(&name, "{s}next_{d}", .{ own, i }), &t.logits[0], limit);
        // Where the heads that are watched looked. Shares answer to the shortened
        // weights more than what comes out of 30 layers does.
        if (t.second and i != 0) try compare(try std.fmt.bufPrint(&name, "{s}look_{d}", .{ own, i }), try t.looked(h, Static.got[0..teller.looks_most]), 5e-2);
        if (i < after.len) try t.follow(h, after[i], i);
    }
}
