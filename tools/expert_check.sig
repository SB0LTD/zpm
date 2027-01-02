//! Finds out which experts of a model made of experts matter least, for an
//! export without them (export_model --leave-out), as REAP does it: see
//! src/decoder/experts.sig. The model runs on the processor.
//!
//!   expert_check --model FILE.gguf --percent 25 --out NAME-experts.json
//!   expert_check --model FILE.gguf --loss TEXT
//!   expert_check --model FILE.gguf --matrix NAME.imatrix.gguf
//!
//! The model needs samples to run on. With `--texts` they come from a file:
//! .jsonl with a row a line (messages go through the chat template, of other
//! rows all texts are joined), or any plain text. Without, the model writes
//! them itself: it gets the start of a conversation and writes the question,
//! then the answer (Xu and others, "Magpie", arXiv 2406.08464; that a model's
//! own text serves to calibrate: Williams and others, "Self-calibration for
//! Language Model Quantization and Pruning", arXiv 2410.17170).
//!
//! The report has the scores of all experts. When it is there already, made
//! with the same model and samples, only the choice is made again. `--loss`
//! says how well a model foresees a text, in nats for a token: with it one
//! sees what an export lost. `--matrix` writes how much each column of every
//! matrix mattered while the model read the samples, an importance matrix as
//! export_model and llama.cpp take it (src/decoder/inputs.sig); that works
//! with every model of this engine. MODEL may also be a folder with
//! config.json and safetensors, which is rounded in memory to `--round`.
//!
//! Every output line is one JSON object, as of export_model:
//!   {"ev":"progress","phase":"loading|checking","done":123,"total":456}
//!   {"ev":"note","text":"..."}
//!   {"ev":"file","path":"...","bytes":123,"planned":false}
//!   {"ev":"loss","loss":2.31,"tokens":1234}
//!   {"ev":"done","ms":1234}
//!   {"ev":"error","code":"...","message":"...","about":"..."}
//!   {"ev":"cancelled"}
//! {"op":"cancel"} on standard input stops it. Exit code 0: done, 1: failed,
//! 2: cancelled, 3: wrong arguments.
const std = @import("std");
const builtin = @import("builtin");
const process = @import("sig_process");
const pull = @import("json_pull");
const stdio = @import("engine_stdio");
const db = @import("db_file");
const exported = @import("model_export");
const kernels = @import("tts_kokoro").kernels;
const protocol = @import("engine_protocol");
const decoder = @import("decoder");
const engine = decoder.engine;
const Value = decoder.json.Value;
const reports = exported.experts;

const usage =
    \\expert_check --model FILE.gguf (--percent N --out FILE | --loss TEXT | --matrix FILE) [options]
    \\
    \\  --percent N     so many of 100 experts of each layer go
    \\  --out FILE      where the report goes
    \\  --loss TEXT     only says how well the model foresees this text
    \\  --matrix FILE   writes an importance matrix, as GGUF
    \\  --round T       numbers of a folder: F16, Q8_0 or Q4_K_M (Q8_0, from
    \\                  30 GB on Q4_K_M)
    \\  --texts FILE    samples: .jsonl or plain text (the model writes them)
    \\  --samples N     how many (512)
    \\  --length N      the most tokens of each, 64 to 4096 (256)
    \\  --seed N        for what the model writes (0)
    \\  --threads N     of the processor (as many as it has, up to 16)
    \\  --exact         every number as f32, slow: for tests
    \\
;

var it: engine.Engine = .{};
var host: stdio.Host = undefined;
var out_line: [32768]u8 = undefined;
var typed: [4096]u8 = undefined;
var typed_len: usize = 0;
var input_open = true;
var cancelled = false;
var last_look: u64 = 0;
var last_report: u64 = 0;

fn begin(kind: []const u8) pull.Writer {
    var w = pull.Writer.init(out_line[0 .. out_line.len - 1]);
    w.beginObject();
    w.field("ev", kind);
    return w;
}
fn send(w: *pull.Writer) void {
    w.endObject();
    if (w.overflow) return;
    const n = w.bytes().len;
    out_line[n] = '\n';
    // Nobody listens any more: stop at the next chance.
    host.write(out_line[0 .. n + 1]) catch {
        cancelled = true;
    };
}
fn failed(code: []const u8, message: []const u8, about: []const u8) u8 {
    var w = begin("error");
    w.field("code", code);
    w.field("message", message);
    w.field("about", about[0..@min(about.len, 4000)]);
    send(&w);
    return 1;
}
fn wrong(message: []const u8, about: []const u8) u8 {
    _ = failed("WrongArguments", message, about);
    return 3;
}
fn progress(phase: []const u8, done: u64, total: u64) void {
    const now = host.nowNs();
    if (now -% last_report < 200 * std.time.ns_per_ms and done != total and done != 0) return;
    last_report = now;
    var w = begin("progress");
    w.field("phase", phase);
    w.key("done");
    w.int(@intCast(done));
    w.key("total");
    w.int(@intCast(total));
    send(&w);
}
fn stopped() bool {
    const now = host.nowNs();
    if (cancelled or !input_open or now -% last_look < 50 * std.time.ns_per_ms) return cancelled;
    last_look = now;
    while (host.tryRead(typed[typed_len..]) catch null) |n| {
        if (n == 0) {
            input_open = false;
            break;
        }
        typed_len += n;
        while (std.mem.indexOfScalar(u8, typed[0..typed_len], '\n')) |end| {
            if (Value.parse(typed[0..end]).get("op").is("cancel")) cancelled = true;
            std.mem.copyForwards(u8, &typed, typed[end + 1 .. typed_len]);
            typed_len -= end + 1;
        }
        if (typed_len == typed.len) typed_len = 0;
    }
    return cancelled;
}
const Loading = struct {
    pub fn at(_: Loading, fraction: f32) !void {
        progress("loading", @intFromFloat(@min(1, @max(0, fraction)) * 1000), 1000);
        if (stopped()) return error.Cancelled;
    }
};

// ── What the model runs on ──────────────────────────────────────────────────

const Codec = engine.Codec;
const Sink = decoder.chat.TokenSink(Codec, decoder.chat.NoOwnTokens);
var codec: Codec = .{ .text = &it.text };
var ids: [1 << 17]u32 = undefined;
var text_room: [1 << 20]u8 = undefined;
var word_room: [1 << 20]u8 = undefined;
var scratch: [4096]u8 = undefined;

/// The tokens of the template before and after what a user says.
const Frame = struct {
    sink: Sink,
    cut: ?usize = null,

    pub fn literal(f: *Frame, text: []const u8) !void {
        try f.sink.literal(text);
    }
    pub fn data(f: *Frame, _: []const u8) !void {
        try f.sink.flush();
        if (f.cut == null) f.cut = f.sink.count;
    }
};
const Talk = struct {
    /// Tokens until the sample is whole; the place in the conversation.
    left: u32 = 0,
    place: u32 = 0,
    asking: bool = true,
    /// Tokens that the template gives, and how many of them were read.
    given: []const u32 = &.{},
    at: usize = 0,
    /// Then the one that was drawn.
    drawn: u32 = 0,
    random: std.Random.DefaultPrng = undefined,

    fn give(t: *Talk, list: []const u32) void {
        t.given = list;
        t.at = 0;
    }
};
/// A token by its probability; `u` from 0 up to 1.
fn draw(scores: []const f32, u: f64) u32 {
    const most = std.mem.max(f32, scores);
    // What lies further below is one in half a billion.
    const low = most - 20;
    var sum: f64 = 0;
    for (scores) |x| if (x > low) {
        sum += @exp(x - most);
    };
    var rest = u * sum;
    var last: u32 = 0;
    for (scores, 0..) |x, i| if (x > low) {
        last = @intCast(i);
        rest -= @exp(x - most);
        if (rest < 0) break;
    };
    return last;
}
/// The model talks with itself, in many conversations at once. A
/// conversation that ends makes room for another in the same sample.
fn ownTexts(samples: u32, length: u32, seed: u32) !u64 {
    var frame: Frame = .{ .sink = .{ .codec = &codec, .own = .{}, .out = &ids, .text = &text_room } };
    try decoder.chat.render(.{ .dialect = &it.chat, .messages = &.{.{ .role = .user, .content = "x" }}, .thinking = false, .scratch = &scratch }, &frame);
    try frame.sink.flush();
    const ends = it.text.ends[0..1];
    const all = ids[0..frame.sink.count];
    const cut = frame.cut orelse return error.NoTemplate;
    const first = [_]u32{it.text.bos orelse ends[0]};
    // A template may give nothing at all.
    const before: []const u32 = if (cut > 0) all[0..cut] else &first;
    const after: []const u32 = if (cut < all.len) all[cut..] else ends;
    if (before.len + after.len + 32 > length) return error.TemplateLong;

    var talks: [engine.most_slots]Talk = @splat(.{});
    const slots = it.decoder.plan.slots;
    var begun: u32 = 0;
    var read: u64 = 0;
    while (true) {
        var tokens: [engine.most_slots]u32 = undefined;
        var rows: [engine.most_slots]decoder.Row = undefined;
        var who: [engine.most_slots]usize = undefined;
        var n: usize = 0;
        for (talks[0..slots], 0..) |*t, slot| {
            if (t.left == 0) {
                if (begun == samples) continue;
                t.* = .{ .left = length, .random = .init((@as(u64, seed) << 32) + begun) };
                t.give(before);
                begun += 1;
            }
            tokens[n] = if (t.at < t.given.len) t.given[t.at] else t.drawn;
            rows[n] = .{ .slot = @intCast(slot), .place = t.place };
            who[n] = slot;
            n += 1;
        }
        if (n == 0) return read;
        try it.write(tokens[0..n], rows[0..n]);
        for (who[0..n], 0..) |slot, row| {
            const t = &talks[slot];
            t.left -= 1;
            t.place += 1;
            if (t.at < t.given.len) t.at += 1;
            if (t.at < t.given.len or t.left == 0) continue;
            t.drawn = draw(it.scores(row), t.random.random().float(f64));
            if (!it.text.isEnd(t.drawn)) continue;
            if (!t.asking) t.place = 0;
            t.give(if (t.asking) after else before);
            t.asking = !t.asking;
        }
        read += n;
        progress("checking", read, @as(u64, samples) * length);
        if (stopped()) return error.Cancelled;
    }
}

/// Some texts of a file, evenly from all of it.
const Texts = struct {
    all: []const u8,
    rows: bool,
    /// How many there are, and how many are wanted of them.
    count: usize = 0,
    want: usize = 0,
    next_one: usize = 0,
    at: usize = 0,

    fn of(all: []const u8, path: []const u8, length: usize, samples: usize) Texts {
        var t: Texts = .{ .all = all, .rows = std.ascii.endsWithIgnoreCase(path, ".jsonl") };
        if (t.rows) {
            while (t.line() != null) t.count += 1;
            t.at = 0;
            // About as many characters as a sample has tokens.
        } else t.count = @max(1, all.len / (length * 5));
        t.want = @min(samples, t.count);
        return t;
    }
    fn line(t: *Texts) ?[]const u8 {
        while (t.at < t.all.len) {
            const end = std.mem.indexOfScalarPos(u8, t.all, t.at, '\n') orelse t.all.len;
            const s = std.mem.trim(u8, t.all[t.at..end], " \t\r");
            t.at = end + 1;
            if (s.len > 0) return s;
        }
        return null;
    }
    fn next(t: *Texts) ?[]const u8 {
        while (t.next_one < t.count) {
            const i = t.next_one;
            t.next_one += 1;
            const row = if (t.rows) t.line().? else "";
            if (i * t.want / t.count == (i + 1) * t.want / t.count) continue;
            return if (t.rows) row else t.all[t.border(i)..t.border(i + 1)];
        }
        return null;
    }
    /// Not inside a character.
    fn border(t: *const Texts, i: usize) usize {
        var p = @as(u64, t.all.len) * i / t.count;
        while (p < t.all.len and t.all[@intCast(p)] & 0xc0 == 0x80) p += 1;
        return @intCast(p);
    }
};
fn short(s: []const u8, most: usize) []const u8 {
    if (s.len <= most) return s;
    var n = most;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}
fn tokensOf(text: []const u8, rows: bool, length: usize) ![]const u32 {
    // No token is shorter than a sixteenth of what is kept here.
    const most = length * 16;
    var plain = text;
    if (rows) {
        const v = Value.parse(text);
        if (!v.isObject()) return error.BadRow;
        if (try talkOf(v, most)) |list| return list[0..@min(list.len, length)];
        var n: usize = 0;
        var fields = v.members();
        while (fields.next()) |f| {
            if (!f.value.isString() or n >= most) continue;
            const s = short(try f.value.text(&word_room), most);
            if (n > 0) {
                @memcpy(text_room[n..][0..2], "\n\n");
                n += 2;
            }
            @memcpy(text_room[n..][0..s.len], s);
            n += s.len;
        }
        plain = text_room[0..n];
    }
    var n: usize = 0;
    if (it.text.begins) if (it.text.bos) |id| {
        ids[0] = id;
        n = 1;
    };
    n += try it.text.encode(short(plain, most), ids[n..]);
    return ids[0..@min(n, length)];
}
/// A row that is a conversation, in the words of the model's template. Null:
/// it is none, or one that the template does not take.
fn talkOf(v: Value, most: usize) !?[]const u32 {
    const list = if (v.get("messages").isArray()) v.get("messages") else v.get("conversations");
    if (!list.isArray()) return null;
    var messages: [64]protocol.Message = undefined;
    var n: usize = 0;
    var used: usize = 0;
    var given = list.items();
    while (given.next()) |m| {
        if (n == messages.len or used >= most) break;
        const said = if (m.get("content").there()) m.get("content") else m.get("value");
        const who = if (m.get("role").there()) m.get("role") else m.get("from");
        const role: protocol.Role = if (who.is("user") or who.is("human")) .user else if (who.is("assistant") or who.is("gpt")) .assistant else if (who.is("system")) .system else continue;
        if (!said.isString()) continue;
        const s = short(try said.text(word_room[used..]), most);
        messages[n] = .{ .role = role, .content = s };
        used += said.raw.len;
        n += 1;
    }
    if (n == 0) return null;
    var sink: Sink = .{ .codec = &codec, .own = .{}, .out = &ids, .text = &text_room };
    decoder.chat.render(.{ .dialect = &it.chat, .messages = messages[0..n], .thinking = false, .scratch = &scratch }, &sink) catch return null;
    try sink.flush();
    return ids[0..sink.count];
}
fn givenTexts(texts: *Texts, length: usize) !u64 {
    var read: u64 = 0;
    var done: usize = 0;
    while (texts.next()) |text| {
        const tokens = try tokensOf(text, texts.rows, length);
        var at: usize = 0;
        while (at < tokens.len) {
            const n: usize = @min(it.decoder.batch, tokens.len - at);
            try it.read(0, tokens[at..][0..n], null, at, engine.Never{});
            at += n;
        }
        read += tokens.len;
        done += 1;
        progress("checking", done, texts.want);
        if (stopped()) return error.Cancelled;
    }
    return if (read == 0) error.NoTexts else read;
}
/// The mean of -log p of every token but the first of each text.
fn lossOf(texts: *Texts, length: usize) !struct { f64, u64 } {
    const size = it.model.vocabulary;
    var room = try decoder.reserve(4 * size * it.decoder.batch);
    defer room.close();
    const scores = try room.view(f32, 0, size * it.decoder.batch);
    var sum: f64 = 0;
    var count: u64 = 0;
    var done: usize = 0;
    while (texts.next()) |text| {
        const tokens = try tokensOf(text, texts.rows, length);
        var at: usize = 0;
        while (at < tokens.len) {
            const n: usize = @min(it.decoder.batch, tokens.len - at);
            for (it.rows[0..n], at..) |*row, place| row.* = .{ .slot = 0, .place = @intCast(place) };
            try it.decoder.read(.{ .tokens = tokens[at..][0..n], .rows = it.rows[0..n], .prompt = true, .to = scores }, engine.Never{});
            for (0..n) |i| {
                if (at + i + 1 >= tokens.len) break;
                const line = scores[i * size ..][0..size];
                const most = std.mem.max(f32, line);
                var all: f64 = 0;
                for (line) |x| all += @exp(x - most);
                sum += @log(all) + most - line[tokens[at + i + 1]];
                count += 1;
            }
            at += n;
        }
        done += 1;
        progress("checking", done, texts.want);
        if (stopped()) return error.Cancelled;
    }
    return if (count == 0) error.NoTexts else .{ sum / @as(f64, @floatFromInt(count)), count };
}

// ── The report ──────────────────────────────────────────────────────────────

fn save(path: []const u8, r: *const reports.Report, space: *exported.Storage) !void {
    try put(path, try r.write(space), space);
}
/// The whole file at once, in the place of an older one.
fn put(path: []const u8, text: []const u8, space: *exported.Storage) !void {
    const other = try space.print("{s}.new", .{path});
    if (exported.partial_file.exists(other)) try db.remove(other);
    {
        var f = try db.File.createExclusive(other);
        defer f.close();
        try f.appendAll(text);
        try f.sync();
    }
    try db.replaceAtomic(other, path);
    var w = begin("file");
    w.field("path", path);
    w.key("bytes");
    w.int(@intCast(text.len));
    w.key("planned");
    w.boolean(false);
    send(&w);
}
fn note(comptime format: []const u8, args: anytype) void {
    var b: [500]u8 = undefined;
    var w = begin("note");
    w.field("text", std.fmt.bufPrint(&b, format, args) catch return);
    send(&w);
}

const Given = struct {
    model: []const u8 = "",
    out: []const u8 = "",
    texts: []const u8 = "",
    loss: []const u8 = "",
    matrix: []const u8 = "",
    round: []const u8 = "",
    percent: u32 = 0,
    samples: u32 = 512,
    length: u32 = 256,
    seed: u32 = 0,
    threads: u32 = 0,
    exact: bool = false,
};
var argument: [32768]u8 = undefined;
var arguments: [32768]u8 = undefined;

pub fn main(init: std.process.Init) !void {
    host = stdio.Host.open() catch std.process.exit(3);
    const start = host.nowNs();
    const code = run(init) catch |raw| code: {
        const err: anyerror = raw;
        if (err == error.Cancelled or cancelled) break :code 2;
        break :code failed(@errorName(err), switch (err) {
            error.NoTemplate, error.TemplateLong => "The model's chat template does not fit into a sample. Give it texts, or longer samples.",
            error.BadRow, error.BadJson => "A line of the texts is not a row of JSON.",
            error.TextTooLong, error.TokenCapacity => "A row of the texts is too long.",
            error.NoTexts => "There is no text in this file.",
            error.WorkspaceFull, error.MemoryReservationFailed => "There is not enough memory.",
            error.BrokenNumbers => "The model gives broken numbers.",
            else => "The model could not be checked.",
        }, "");
    };
    if (code == 2) {
        var w = begin("cancelled");
        send(&w);
    }
    if (code == 0) {
        var w = begin("done");
        w.key("ms");
        w.int(@intCast((host.nowNs() - start) / std.time.ns_per_ms));
        send(&w);
    }
    std.process.exit(code);
}

fn run(init: std.process.Init) !u8 {
    var g: Given = .{};
    var words = exported.Storage.init(&arguments);
    var args = process.Argv_Iterator.init(init.minimal.args.vector, &argument);
    _ = try args.next();
    while (try args.next()) |raw| {
        if (std.mem.eql(u8, raw, "--help")) {
            try host.write(usage);
            return 0;
        }
        const name = std.meta.stringToEnum(std.meta.FieldEnum(Given), if (std.mem.startsWith(u8, raw, "--")) raw[2..] else "") orelse return wrong("This argument is not known.", raw);
        if (name == .exact) {
            g.exact = true;
            continue;
        }
        const value = try words.copy(try args.next() orelse return wrong("An argument needs a value.", @tagName(name)));
        switch (name) {
            .exact => unreachable,
            inline .model, .out, .texts, .loss, .matrix, .round => |k| @field(g, @tagName(k)) = value,
            inline .percent, .samples, .length, .seed, .threads => |k| @field(g, @tagName(k)) = std.fmt.parseInt(u32, value, 10) catch return wrong("This is not a number.", value),
        }
    }
    if (g.model.len == 0 or @as(u8, @intFromBool(g.out.len > 0)) + @intFromBool(g.loss.len > 0) + @intFromBool(g.matrix.len > 0) != 1) return wrong("--model is needed, and --out, --loss or --matrix; --help shows all.", "");
    if (g.samples == 0 or g.samples > 1 << 20 or g.length < 64 or g.length > 4096) return wrong("There is at least one sample, of 64 to 4096 tokens.", "");
    const wide = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    if (wide and kernels.Isa.detect() == .portable) return failed("OldProcessor", "This needs a processor with AVX2.", "");

    var region = try decoder.reserve(256 << 20);
    defer region.close();
    var space = exported.Storage.init(region.bytes);
    const is_folder = exported.disk.isFolder(g.model);
    const rounding: ?exported.mix.Quality = if (g.round.len == 0) null else exported.mix.Quality.fromLabel(g.round) orelse return wrong("This number format is not known.", g.round);
    if (g.matrix.len > 0 and !exported.disk.makeFolder(exported.disk.parent(g.matrix))) return failed("OutputFolder", "The output folder could not be made.", g.matrix);
    var made: reports.Made = .{ .model = std.fs.path.basename(g.model), .from = g.texts, .samples = g.samples, .length = g.length, .seed = g.seed };
    var many: u32 = 0;
    var used: u32 = 0;
    var stay: usize = 0;
    if (g.out.len > 0) {
        // The header alone says whether it can be done at all.
        const mark = space.mark();
        var c: exported.catalog.Catalog = .{};
        if (is_folder) {
            c.openFolder(g.model, &space) catch |err| return failed(@errorName(err), "This is not a model folder that can be read.", g.model);
        } else c.openGguf(g.model, 128 << 20, &space) catch |err| return failed(@errorName(err), "This is not a GGUF file that can be read.", g.model);
        defer c.close();
        for (c.file_sizes) |s| made.bytes += s;
        if (is_folder) {
            const about = try space.print("{s}/config.json", .{g.model});
            const text = exported.catalog.readText(about, &space) catch return failed("ModelConfigBad", "The model's config.json can not be read.", about);
            many, used = exported.expertsOf(text);
        } else {
            const h = &c.gguf.?;
            const architecture = if (h.find("general.architecture")) |k| k.str() orelse "" else "";
            if (reports.knows(architecture)) {
                many = numberOf(h, architecture, "expert_count");
                used = numberOf(h, architecture, "expert_used_count");
            }
        }
        space.release(mark);
        if (many == 0) return failed("NoExperts", "This model is not made of experts, or in a way that is not known here.", "");
        stay = reports.staying(many, used, g.percent) orelse return failed("TooFewExperts", "So many experts can not go: a token would no longer find as many as it is sent to.", "");
        if (!exported.disk.makeFolder(exported.disk.parent(g.out))) return failed("OutputFolder", "The output folder could not be made.", g.out);
    }
    const path = if (g.loss.len > 0) g.loss else g.texts;
    var file: ?std.Io.File.MemoryMap = null;
    defer if (file) |*f| f.destroy(init.io);
    if (path.len > 0) file = engine.Engine.map(init.io, path) catch return failed("TextsUnreadable", "The file with the texts can not be read, or is empty.", path);
    var texts: Texts = undefined;
    if (file) |*f| {
        texts = .of(f.memory, path, g.length, g.samples);
        made.from_bytes = f.memory.len;
        // As many as there are.
        made.samples = @intCast(texts.want);
        if (texts.want == 0) return error.NoTexts;
    }
    if (g.out.len > 0) switch (try again(g.out, &made, many, used, stay, &space)) {
        .done => return 0,
        .needed => {},
        .foreign => return failed("OutputExists", "This file is there already, and is no report about experts.", g.out),
    };

    const threads = if (g.threads > 0) g.threads else @min(16, decoder.fast() orelse (std.Thread.getCpuCount() catch 1));
    const slots: usize = if (path.len > 0) 1 else @min(engine.most_slots, g.samples);
    it.open(init.io, g.model, .{ .context = g.length, .slots = slots, .threads = @min(32, threads), .card = 0, .exact = g.exact, .round = rounding orelse roundOf(g.model, is_folder, &space) }, Loading{}) catch {
        if (cancelled) return error.Cancelled;
        return failed("LoadFailed", "The model can not be run.", it.problem());
    };
    defer it.close(init.io);
    if (it.decoder.plan.context < g.length) return failed("ShortModel", "The model was made for shorter texts than such samples.", "");
    if (g.loss.len > 0) {
        const loss, const tokens = try lossOf(&texts, g.length);
        var b: [64]u8 = undefined;
        var w = begin("loss");
        w.key("loss");
        w.raw(std.fmt.bufPrint(&b, "{d:.6}", .{loss}) catch unreachable);
        w.key("tokens");
        w.int(@intCast(tokens));
        send(&w);
        return 0;
    }

    if (g.matrix.len > 0) return measure(&g, &texts, path);

    const layers = it.model.layers;
    var scores: decoder.experts.Scores = .{ .experts = many, .sums = try space.take(f64, layers.len * many), .tokens = try space.take(u64, layers.len * many) };
    @memset(scores.sums, 0);
    @memset(scores.tokens, 0);
    it.decoder.watched = &scores;
    const read = if (path.len > 0) try givenTexts(&texts, g.length) else try ownTexts(g.samples, g.length, g.seed);

    var with: usize = 0;
    for (layers) |*l| with += @intFromBool(l.router.out > 0);
    var report: reports.Report = .{ .made = made, .experts = many, .used = used, .stay = @intCast(stay), .layers = try space.take(reports.Layer, with) };
    var n: usize = 0;
    var unseen: usize = 0;
    for (layers, 0..) |*l, i| if (l.router.out > 0) {
        const to = &report.layers[n];
        n += 1;
        to.* = .{ .layer = @intCast(i), .kept = try space.take(u32, stay), .scores = try space.take(f64, many), .tokens = scores.tokens[i * many ..][0..many] };
        for (to.scores, 0..) |*s, e| {
            s.* = scores.of(i, e);
            if (!std.math.isFinite(s.*)) return failed("BrokenNumbers", "The model gives broken numbers.", "");
            unseen += @intFromBool(to.tokens[e] == 0);
        }
        reports.choose(to.scores, to.tokens, to.kept);
    };
    note("The experts of {d} layers were tried out with {d} tokens.", .{ with, read });
    if (unseen > 0) note("{d} of {d} experts were not used by any of them. More samples make the choice surer.", .{ unseen, with * many });
    try save(g.out, &report, &space);
    return 0;
}
/// The model reads the samples, and what went into its matrices is written.
fn measure(g: *const Given, texts: *Texts, path: []const u8) !u8 {
    const m = &it.model;
    const each = @max(1, m.experts);
    // The sums, and the file that is made of them.
    var region = try decoder.reserve((64 << 20) + m.layers.len * (8 + 2 * each) * @max(m.width, m.heads * m.head, 2 * m.inner) * 24);
    defer region.close();
    var space = exported.Storage.init(region.bytes);
    var sums: decoder.inputs.Inputs = try .init(m, &space);
    it.decoder.measured = &sums;
    defer it.decoder.measured = null;
    const read = if (path.len > 0) try givenTexts(texts, g.length) else try ownTexts(g.samples, g.length, g.seed);
    const all = try sums.write(std.fs.path.basename(path), @intCast(if (path.len > 0) texts.want else g.samples), g.length, &space);
    note("{d} layers were measured with {d} tokens.", .{ m.layers.len, read });
    try put(g.matrix, all, &space);
    return 0;
}
/// What a folder's numbers become in memory: 8 bits, or less for a model that
/// would not fit with them.
fn roundOf(path: []const u8, is_folder: bool, space: *exported.Storage) exported.mix.Quality {
    if (!is_folder) return .f16;
    const mark = space.mark();
    defer space.release(mark);
    var c: exported.catalog.Catalog = .{};
    c.openFolder(path, space) catch return .q8_0;
    defer c.close();
    var bytes: u64 = 0;
    for (c.file_sizes) |s| bytes += s;
    return if (bytes > 30_000_000_000) .q4_k_m else .q8_0;
}
fn numberOf(h: *const exported.gguf.Header, architecture: []const u8, name: []const u8) u32 {
    var b: [160]u8 = undefined;
    const k = h.find(std.fmt.bufPrint(&b, "{s}.{s}", .{ architecture, name }) catch return 0) orelse return 0;
    return std.math.cast(u32, k.unsigned() orelse 0) orelse 0;
}
/// The report is there already and has the same scores: only the choice is
/// made again.
fn again(path: []const u8, made: *const reports.Made, many: u32, used: u32, stay: usize, space: *exported.Storage) !enum { done, needed, foreign } {
    const mark = space.mark();
    defer space.release(mark);
    if (!exported.partial_file.exists(path)) return .needed;
    const text = exported.catalog.readText(path, space) catch return .foreign;
    var r = reports.read(text, space) catch return .foreign;
    if (!r.made.same(made) or r.experts != many or r.used != used) return .needed;
    r.stay = @intCast(stay);
    for (r.layers) |*l| {
        l.kept = try space.take(u32, stay);
        reports.choose(l.scores, l.tokens, l.kept);
    }
    note("The experts were tried out before with the same samples.", .{});
    try save(path, &r, space);
    return .done;
}

test "a token by its probability" {
    const scores = [_]f32{ -100, 0, @log(@as(f32, 3)), -1e30 };
    try std.testing.expectEqual(@as(u32, 1), draw(&scores, 0));
    try std.testing.expectEqual(@as(u32, 1), draw(&scores, 0.24));
    try std.testing.expectEqual(@as(u32, 2), draw(&scores, 0.26));
    try std.testing.expectEqual(@as(u32, 2), draw(&scores, 0.9999999));
}
test "texts are taken evenly" {
    var t: Texts = .of("a\n\n b \nc\nd", "x.JSONL", 64, 2);
    try std.testing.expect(t.count == 4 and t.want == 2);
    try std.testing.expectEqualStrings("b", t.next().?);
    try std.testing.expectEqualStrings("d", t.next().?);
    try std.testing.expect(t.next() == null);
    // Plain text: all of it, and no character is cut.
    const all = "\u{e4}" ** 1000;
    t = .of(all, "x.txt", 64, 100);
    var n: usize = 0;
    while (t.next()) |s| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(s));
        n += s.len;
    }
    try std.testing.expect(n == all.len and t.count == 6);
    try std.testing.expectEqualStrings("\u{e4}", short("\u{e4}\u{e4}", 3));
}
