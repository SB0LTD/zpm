//! Recordings of any length to phrases with times, a window of 30 seconds at
//! a time, by the rules Whisper was published with: tokens for the times in
//! pairs, the written text as a hint for the next window, a second try with
//! some chance when the first runs in circles.
const std = @import("std");
const network = @import("model.sig");
const files = @import("file.sig");
const sound = @import("../sound_in.sig");
const mel = @import("mel.sig");
const Words = @import("words.sig").Words;
const Cancel = network.Cancel;

/// Failed: the card did not do its work.
pub const Fault = error{ Cancelled, Failed };

/// The network that hears and writes, on the processor or on a card.
pub const Net = struct {
    context: *anyopaque,
    shape: files.Shape,
    /// As `Model.hear`, `Model.next` and `Model.rewind`.
    hearing: *const fn (*anyopaque, []const f32, Cancel) Fault!void,
    writing: *const fn (*anyopaque, []const u32, Cancel) Fault![]f32,
    back: *const fn (*anyopaque, usize) void,

    pub fn of(comptime T: type, x: *T) Net {
        const S = struct {
            fn hear(raw: *anyopaque, samples: []const f32, cancel: Cancel) Fault!void {
                return @as(*T, @ptrCast(@alignCast(raw))).hear(samples, cancel);
            }
            fn next(raw: *anyopaque, tokens: []const u32, cancel: Cancel) Fault![]f32 {
                return @as(*T, @ptrCast(@alignCast(raw))).next(tokens, cancel);
            }
            fn rewind(raw: *anyopaque, position: usize) void {
                @as(*T, @ptrCast(@alignCast(raw))).rewind(position);
            }
        };
        return .{ .context = x, .shape = x.shape, .hearing = &S.hear, .writing = &S.next, .back = &S.rewind };
    }
    fn hear(self: *const Net, samples: []const f32, cancel: Cancel) Fault!void {
        return self.hearing(self.context, samples, cancel);
    }
    fn next(self: *const Net, tokens: []const u32, cancel: Cancel) Fault![]f32 {
        return self.writing(self.context, tokens, cancel);
    }
    fn rewind(self: *const Net, position: usize) void {
        self.back(self.context, position);
    }
};

/// ISO 639-1 where there is one, in the order of the model's tokens.
pub const languages = [_][]const u8{ "en", "zh", "de", "es", "ru", "ko", "fr", "ja", "pt", "tr", "pl", "ca", "nl", "ar", "sv", "it", "id", "hi", "fi", "vi", "he", "uk", "el", "ms", "cs", "ro", "da", "hu", "ta", "no", "th", "ur", "hr", "bg", "lt", "la", "mi", "ml", "cy", "sk", "te", "fa", "lv", "bn", "sr", "az", "sl", "kn", "et", "mk", "br", "eu", "is", "hy", "ne", "mn", "bs", "kk", "sq", "sw", "gl", "mr", "pa", "si", "km", "sn", "yo", "so", "af", "oc", "ka", "be", "tg", "sd", "gu", "am", "yi", "lo", "uz", "fo", "ht", "ps", "tk", "nn", "mt", "sa", "lb", "my", "bo", "tl", "mg", "as", "tt", "haw", "ln", "ha", "ba", "jw", "su", "yue" };

pub fn languageOf(code: []const u8) ?usize {
    for (languages, 0..) |l, i| if (std.mem.eql(u8, l, code)) return i;
    return null;
}

/// The marks after the words of the vocabulary.
const Marks = struct {
    end: u32,
    start: u32,
    language: u32,
    languages: u32,
    /// Into English.
    translate: u32,
    transcribe: u32,
    earlier: u32,
    silence: u32,
    untimed: u32,
    /// Time 0; 20 ms each.
    time: u32,

    fn of(vocabulary: usize) Marks {
        // 51864: English only. Then 99 languages, then 100.
        const multilingual = vocabulary > 51_864;
        const end: u32 = if (multilingual) 50_257 else 50_256;
        const count: u32 = if (vocabulary > 51_865) 100 else 99;
        const after = end + 2 + count;
        return .{
            .end = end,
            .start = end + 1,
            .language = end + 2,
            .languages = if (multilingual) count else 0,
            .translate = after,
            .transcribe = after + 1,
            .earlier = after + 3,
            .silence = after + 4,
            .untimed = after + 5,
            .time = after + 6,
        };
    }
};

pub const Options = struct {
    /// Null: heard from the first window that is not silent.
    language: ?usize = null,
    /// Names and words that will be said, as the user wrote them. The model
    /// reads them as if they had been said just before each window.
    hint: []const u8 = "",
    /// Written in English, whatever is spoken: only where `translates` says so.
    english: bool = false,
};

pub const Sink = struct {
    context: *anyopaque,
    /// Whole phrases in order. An error ends the work.
    phrase: *const fn (*anyopaque, from_ms: u64, to_ms: u64, text: []const u8) error{Sink}!void,
    /// Done and all, in ms of the recording.
    progress: *const fn (*anyopaque, done: u64, all: u64) error{Sink}!void,
};

pub const Summary = struct {
    /// Null: nothing was heard, or an English model.
    language: ?usize = null,
    windows: u32 = 0,
    /// Windows without speech.
    silent: u32 = 0,
    /// Windows the model stayed unsure about; their text may be wrong.
    unsure: u32 = 0,
    tokens: u64 = 0,
    /// The hint was too long; its end was not used.
    hint_cut: bool = false,
    hear_ns: u64 = 0,
    write_ns: u64 = 0,
};

const max_hint = 96;
/// Tokens of the user's hint. With the text before, the mark for it and
/// those of the start it is no more than half of what the model can hold,
/// as with the published one.
const max_names = 120;
const max_written = 448;
const temperatures = [_]f32{ 0, 0.4, 0.8 };

const Written = struct {
    tokens: [max_written]u32 = undefined,
    n: usize = 0,
    /// Mean log chance of a token.
    mean: f32 = 0,
    silence: f32 = 0,
    circling: bool = false,
    /// No room for the end.
    cut: bool = false,

    fn slice(self: *const Written) []const u32 {
        return self.tokens[0..self.n];
    }
    fn good(self: *const Written) bool {
        return !self.circling and !self.cut and self.mean > -1;
    }
};

/// Keep it static.
pub const Transcriber = struct {
    model: Net,
    file: *const files.File,
    marks: Marks,
    words: Words,
    /// The user's hint.
    name: [max_names]u32,
    names: usize,
    english: bool,
    /// Tokens never written: marks, notes, brackets.
    barred: [files.max_vocabulary]bool,
    blank: ?u32,
    samples: [network.WINDOW_SAMPLES + mel.WINDOW]f32,
    hint: [max_hint]u32,
    hints: usize,
    now: ?*const fn () u64 = null,

    pub fn init(self: *Transcriber, model: Net, file: *const files.File) void {
        self.model = model;
        self.file = file;
        self.marks = .of(file.shape.vocabulary);
        self.hints = 0;
        self.names = 0;
        self.english = false;
        self.words.init(file.texts[0..@min(file.text_count, self.marks.end)]);
        self.now = null;
        self.blank = null;
        for (self.barred[0..file.shape.vocabulary], 0..) |*b, i| b.* = i > self.marks.end and i < self.marks.time;
        for (file.texts[0..@min(file.text_count, self.marks.end)], 0..) |text, i| {
            self.barred[i] = unspoken(text);
            if (std.mem.eql(u8, text, " ")) self.blank = @intCast(i);
        }
    }

    pub fn multilingual(self: *const Transcriber) bool {
        return self.marks.languages != 0;
    }
    /// The models that were made for it have as many layers to write as to
    /// hear. Of the shortened ones ("turbo", with 4 of 32) the makers say that
    /// they were not taught to translate: they would write in the language
    /// that is spoken.
    pub fn translates(self: *const Transcriber) bool {
        return self.multilingual() and self.file.shape.text_layers == self.file.shape.audio_layers;
    }

    pub fn run(self: *Transcriber, in: *sound.Resampler, options: Options, sink: Sink, cancel: Cancel) (Fault || error{Sink})!Summary {
        const all = in.source.samples();
        const half = mel.WINDOW / 2;
        var summary: Summary = .{ .language = if (self.multilingual()) options.language else null };
        self.hints = 0;
        self.english = options.english and self.translates();
        summary.hint_cut = self.expect(options.hint);
        var at: usize = 0;
        while (at < all) {
            try sink.progress(sink.context, ms(at), ms(all));
            // Less than a tenth of a second says nothing.
            if (all - at < network.RATE / 10 and at != 0) break;
            // Silence before the beginning.
            const before = half -| at;
            @memset(self.samples[0..before], 0);
            in.read(at + before - half, self.samples[before..]);
            const room = @min(all - at, network.WINDOW_SAMPLES);
            summary.windows += 1;
            if (quiet(self.samples[half..][0..room])) {
                summary.silent += 1;
                self.hints = 0;
                at += network.WINDOW_SAMPLES;
                continue;
            }
            const t0 = self.clock();
            try self.model.hear(&self.samples, cancel);
            const t1 = self.clock();
            summary.hear_ns += t1 - t0;
            if (self.multilingual() and summary.language == null) summary.language = try self.guess(cancel);

            const S = struct {
                var best: Written = .{};
                var next: Written = .{};
            };
            for (temperatures, 0..) |temperature, i| {
                // At last without the user's words too.
                try self.write(summary.language, temperature, at, i + 1 < temperatures.len, &S.next, cancel);
                summary.tokens += S.next.n;
                if (i == 0 or better(&S.next, &S.best)) S.best = S.next;
                if (S.best.good() or (S.best.silence > 0.6 and !S.best.circling)) break;
                // The hint may be what led astray.
                self.hints = 0;
            }
            summary.write_ns += self.clock() - t1;
            const w = &S.best;
            if (w.silence > 0.6 and w.mean < -1) {
                summary.silent += 1;
                self.hints = 0;
                at += network.WINDOW_SAMPLES;
                continue;
            }
            if (!w.good()) summary.unsure += 1;
            at += try self.phrases(w, at, room, sink);
            if (!w.good()) self.hints = 0;
        }
        try sink.progress(sink.context, ms(all), ms(all));
        return summary;
    }

    fn better(a: *const Written, b: *const Written) bool {
        if (a.circling != b.circling) return b.circling;
        if (a.cut != b.cut) return b.cut;
        return a.mean > b.mean;
    }

    fn clock(self: *const Transcriber) u64 {
        return if (self.now) |now| now() else 0;
    }

    /// Takes the user's hint; whether its end was left out.
    fn expect(self: *Transcriber, hint: []const u8) bool {
        // After a space, as words within a text are.
        var line: [2048]u8 = undefined;
        line[0] = ' ';
        const clean = std.mem.trim(u8, hint, " \t\r\n");
        var kept = @min(clean.len, line.len - 1);
        while (kept > 0 and kept < clean.len and clean[kept] & 0xc0 == 0x80) kept -= 1;
        for (clean[0..kept], line[1..][0..kept]) |c, *to| to.* = if (c < ' ') ' ' else c;
        const got = self.words.encode(line[0 .. 1 + kept], &self.name);
        self.names = if (kept == 0) 0 else got.tokens.len;
        return got.cut or kept < clean.len;
    }

    fn guess(self: *Transcriber, cancel: Cancel) Fault!usize {
        const scores = try self.model.next(&.{self.marks.start}, cancel);
        self.model.rewind(0);
        return std.mem.findMax(f32, scores[self.marks.language..][0..self.marks.languages]);
    }

    /// One window's tokens, marks of time among them.
    fn write(self: *Transcriber, language: ?usize, temperature: f32, seed: u64, named: bool, out: *Written, cancel: Cancel) Fault!void {
        const m = self.marks;
        out.* = .{};
        self.model.rewind(0);
        var random = std.Random.DefaultPrng.init(seed +% @as(u32, @bitCast(temperature)));
        var head: [max_names + max_hint + 2]u32 = undefined;
        comptime std.debug.assert(head.len <= network.max_step);
        var n: usize = 0;
        const names = if (named) self.names else 0;
        if (self.hints + names != 0) {
            head[0] = m.earlier;
            @memcpy(head[1..][0..names], self.name[0..names]);
            @memcpy(head[1 + names ..][0..self.hints], self.hint[0..self.hints]);
            n = names + self.hints + 1;
        }
        head[n] = m.start;
        var scores = try self.model.next(head[0 .. n + 1], cancel);
        out.silence = chance(scores, m.silence);
        if (self.multilingual()) scores = try self.model.next(&.{ m.language + @as(u32, @intCast(language.?)), if (self.english) m.translate else m.transcribe }, cancel);
        const read = n + 1 + @as(usize, if (self.multilingual()) 2 else 0);
        var sum: f64 = 0;
        const most = @min(max_written, self.model.shape.text_context - read);
        while (true) {
            const pick = self.choose(scores, out.slice(), temperature, random.random());
            sum += pick.log;
            if (pick.token == m.end) break;
            out.tokens[out.n] = pick.token;
            out.n += 1;
            if (circles(out.slice())) {
                out.circling = true;
                break;
            }
            if (out.n == most) {
                out.cut = true;
                break;
            }
            scores = try self.model.next(&.{pick.token}, cancel);
        }
        out.mean = @floatCast(sum / @as(f64, @floatFromInt(out.n + 1)));
    }

    const Pick = struct { token: u32, log: f32 };

    fn choose(self: *Transcriber, scores: []f32, written: []const u32, temperature: f32, random: std.Random) Pick {
        const m = self.marks;
        const never = -std.math.inf(f32);
        for (scores, self.barred[0..scores.len]) |*s, b| if (b) {
            s.* = never;
        };
        const n = written.len;
        if (n == 0) {
            // A time first, within the first second.
            @memset(scores[0..m.time], never);
            @memset(scores[m.time + 51 ..], never);
        } else {
            const timed = written[n - 1] >= m.time;
            if (timed) {
                // The end of one phrase and the beginning of the next; after
                // the beginning come words.
                if (n < 2 or written[n - 2] >= m.time) @memset(scores[m.time..], never) else @memset(scores[0..m.end], never);
                if (n == 1) if (self.blank) |b| {
                    scores[b] = never;
                };
            }
            var i = n;
            while (i > 0) {
                i -= 1;
                if (written[i] < m.time) continue;
                // Time does not go back, and no phrase is empty.
                const same = timed and n >= 2 and written[n - 2] < m.time;
                @memset(scores[m.time..@min(scores.len, written[i] + @intFromBool(!same))], never);
                break;
            }
        }
        const all = logSum(scores);
        const word = std.mem.findMax(f32, scores[0..m.time]);
        // All times together against the best word.
        const times = logSum(scores[m.time..]);
        const from: usize = if (times > scores[word]) m.time else 0;
        const some = scores[from..];
        var best = std.mem.findMax(f32, some);
        if (temperature > 0) {
            const top = some[best];
            var total: f64 = 0;
            for (some) |s| total += @exp((s - top) / temperature);
            var left = random.float(f64) * total;
            for (some, 0..) |s, i| {
                left -= @exp((s - top) / temperature);
                if (left <= 0 and s != never) {
                    best = i;
                    break;
                }
            }
        }
        return .{ .token = @intCast(from + best), .log = some[best] - (if (from == 0) all else times) };
    }

    /// Tells the phrases; gives the samples that are dealt with.
    fn phrases(self: *Transcriber, w: *const Written, at: usize, room: usize, sink: Sink) error{Sink}!usize {
        const m = self.marks;
        const tokens = w.slice();
        const n = tokens.len;
        var done: usize = 0;
        for (1..@max(n, 1)) |i| if (tokens[i] >= m.time and tokens[i - 1] >= m.time) {
            try self.phrase(tokens[done..i], at, room, sink);
            done = i;
        };
        const one_at_end = n >= 2 and tokens[n - 1] >= m.time and tokens[n - 2] < m.time;
        if (done == 0 or one_at_end) {
            // Nothing begins after the last phrase: the window is done.
            try self.phrase(tokens[done..], at, room, sink);
            return network.WINDOW_SAMPLES;
        }
        // The rest is heard again with what follows it.
        const steps = tokens[done - 1] - m.time;
        return if (steps == 0) network.WINDOW_SAMPLES else @as(usize, steps) * network.RATE / 50;
    }

    fn phrase(self: *Transcriber, tokens: []const u32, at: usize, room: usize, sink: Sink) error{Sink}!void {
        const m = self.marks;
        var text: [8192]u8 = undefined;
        var len: usize = 0;
        var from: usize = 0;
        var to: usize = room;
        for (tokens, 0..) |t, i| if (t >= m.time) {
            const place = @min(room, @as(usize, t - m.time) * network.RATE / 50);
            if (i == 0) from = place else to = place;
        };
        to = @max(from, to);
        for (tokens) |t| {
            if (t >= m.time) continue;
            const piece = self.file.texts[t];
            // Longer than any real one: told in parts.
            if (len + piece.len > text.len) {
                try tell(text[0..len], at + from, at + to, sink);
                len = 0;
            }
            if (piece.len > text.len) continue;
            @memcpy(text[len..][0..piece.len], piece);
            len += piece.len;
            self.remember(t);
        }
        try tell(text[0..len], at + from, at + to, sink);
    }

    fn remember(self: *Transcriber, token: u32) void {
        if (self.hints == max_hint) {
            std.mem.copyForwards(u32, self.hint[0 .. max_hint - 1], self.hint[1..]);
            self.hints -= 1;
        }
        self.hint[self.hints] = token;
        self.hints += 1;
    }
};

fn tell(raw: []const u8, from: usize, to: usize, sink: Sink) error{Sink}!void {
    var clean: [3 * 8192]u8 = undefined;
    const text = std.mem.trim(u8, whole(raw, &clean), " \n");
    if (text.len != 0) try sink.phrase(sink.context, ms(from), ms(to), text);
}

fn ms(samples: usize) u64 {
    return @as(u64, samples) * 1000 / network.RATE;
}

/// Below -60 dB all over: nothing to hear, and the model would make it up.
fn quiet(samples: []const f32) bool {
    for (samples) |x| if (@abs(x) > 0.001) return false;
    return true;
}

fn logSum(x: []const f32) f32 {
    var most = -std.math.inf(f32);
    for (x) |v| most = @max(most, v);
    if (most == -std.math.inf(f32)) return most;
    var sum: f64 = 0;
    for (x) |v| if (v > most - 30) {
        sum += @exp(v - most);
    };
    return most + @as(f32, @floatCast(@log(sum)));
}
fn chance(x: []const f32, i: usize) f32 {
    return @exp(x[i] - logSum(x));
}

/// The same run of tokens again and again at the end.
fn circles(tokens: []const u32) bool {
    for (1..33) |period| {
        // Someone may well say "no" five times.
        const times: usize = if (period < 4) 12 else if (period < 9) 6 else 4;
        if (tokens.len < period * times) continue;
        const tail = tokens[tokens.len - period * times ..];
        if (std.mem.eql(u32, tail[period..], tail[0 .. tail.len - period])) return true;
    }
    return false;
}

/// Tokens that stand for no speech, as published with the model: brackets,
/// notes, marks of speakers.
fn unspoken(token: []const u8) bool {
    if (std.mem.eql(u8, token, " -") or std.mem.eql(u8, token, " '")) return true;
    const text = if (token.len > 1 and token[0] == ' ') token[1..] else token;
    const marks = [_][]const u8{ "\"", "#", "(", ")", "*", "+", "/", ":", ";", "<", "=", ">", "@", "[", "\\", "]", "^", "_", "`", "{", "|", "}", "~", "「", "」", "『", "』", "<<", ">>", "<<<", ">>>", "--", "---", "-(", "-[", "('", "(\"", "((", "))", "(((", ")))", "[[", "]]", "{{", "}}" };
    for (marks) |x| if (std.mem.eql(u8, text, x)) return true;
    // Notes of music, and their first bytes.
    return std.mem.startsWith(u8, text, "\xe2\x99");
}

/// Valid UTF-8: a byte that is not becomes a replacement mark.
fn whole(raw: []const u8, out: []u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
        const good = len != 0 and i + len <= raw.len and std.unicode.utf8ValidateSlice(raw[i..][0..len]);
        const piece = if (good) raw[i..][0..len] else "\u{fffd}";
        i += if (good) len else 1;
        @memcpy(out[n..][0..piece.len], piece);
        n += piece.len;
    }
    return out[0..n];
}

test "whisper: a hint is read as earlier words, before what was written" {
    const t = std.testing;
    const S = struct {
        var file: files.File = undefined;
        var it: Transcriber = undefined;
        var single: [128][1]u8 = undefined;
        /// What a network was given first.
        var first: [300]u32 = undefined;
        var count: usize = 0;
        var calls: usize = 0;
        var scores: [51_864]f32 = undefined;
        shape: files.Shape,
        fn hear(_: *@This(), _: []const f32, _: Cancel) Fault!void {}
        fn rewind(_: *@This(), _: usize) void {
            calls = 0;
        }
        /// Wants a time, then the end.
        fn next(_: *@This(), tokens: []const u32, _: Cancel) Fault![]f32 {
            if (calls == 0) {
                @memcpy(first[0..tokens.len], tokens);
                count = tokens.len;
            }
            calls += 1;
            @memset(&scores, -20);
            scores[if (calls == 1) 50_363 else 50_256] = 10;
            return &scores;
        }
    };
    S.file.shape = .{ .vocabulary = 51_864, .audio_context = 1500, .state = 128, .heads = 2, .audio_layers = 1, .text_context = 448, .text_layers = 1, .mels = 80 };
    S.file.text_count = 128;
    @memset(&S.file.texts, "");
    for (&S.single, S.file.texts[0..128], 0..) |*one, *to, i| {
        one[0] = @intCast(i);
        to.* = one;
    }
    var net: S = .{ .shape = S.file.shape };
    S.it.init(.of(S, &net), &S.file);
    const m = S.it.marks;
    var out: Written = .{};
    try t.expect(!S.it.expect(" \n"));
    try S.it.write(null, 0, 0, true, &out, .{});
    try t.expectEqualSlices(u32, &.{m.start}, S.first[0..S.count]);
    try t.expect(!S.it.expect("Ann\nBo "));
    S.it.remember('z');
    try S.it.write(null, 0, 0, true, &out, .{});
    try t.expectEqualSlices(u32, &.{ m.earlier, ' ', 'A', 'n', 'n', ' ', 'B', 'o', 'z', m.start }, S.first[0..S.count]);
    try S.it.write(null, 0, 0, false, &out, .{});
    try t.expectEqualSlices(u32, &.{ m.earlier, 'z', m.start }, S.first[0..S.count]);
    // Too much of it: the end is left out, and there is room for the text.
    try t.expect(S.it.expect("ab " ** 60));
    for (0..200) |_| S.it.remember('y');
    try S.it.write(null, 0, 0, true, &out, .{});
    try t.expect(S.count <= 224 and S.first[1] == ' ' and S.first[S.count - 2] == 'y');
}

test "marks, circles and broken text" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 50_364), Marks.of(51_865).time);
    try t.expectEqual(@as(u32, 50_365), Marks.of(51_866).time);
    try t.expectEqual(@as(u32, 50_363), Marks.of(51_864).time);
    try t.expectEqual(@as(u32, 50_359), Marks.of(51_865).transcribe);
    try t.expectEqual(@as(u32, 50_358), Marks.of(51_865).translate);
    try t.expectEqual(@as(u32, 50_359), Marks.of(51_866).translate);
    try t.expectEqual(@as(u32, 50_363), Marks.of(51_866).silence);
    try t.expectEqual(@as(usize, 100), languages.len);
    try t.expectEqual(@as(?usize, 20), languageOf("he"));
    const loop = [_]u32{ 9, 1, 2, 3, 4, 5, 1, 2, 3, 4, 5, 1, 2, 3, 4, 5, 1, 2, 3, 4, 5, 1, 2, 3, 4, 5, 1, 2, 3, 4, 5 };
    try t.expect(circles(&loop) and !circles(loop[0..25]));
    var out: [32]u8 = undefined;
    try t.expectEqualStrings("a\u{fffd}b\u{fffd}", whole("a\xffb\xe2", &out));
    try t.expectEqualStrings("שלום", whole("שלום", &out));
    try t.expect(unspoken(" ♪") and unspoken(" (") and !unspoken(" a") and !unspoken("-"));
    try t.expect(@abs(logSum(&.{ 1, 1, -std.math.inf(f32) }) - 1.6931) < 1e-3);
}
