//! A loaded model behind the engine server: opening it, what it has read,
//! and its tokens. The parts the server asks for stand in engine_serve.sig.
const std = @import("std");
const exported = @import("model_export");
const page_region = @import("page_region");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const Text = @import("text.sig").Text;
const Decoder = @import("decoder.sig").Decoder;
const batch = @import("decoder.sig").batch;
pub const chat = @import("chat.sig");

pub const most_context = 1 << 18;
pub const most_vocabulary = 1 << 18;

pub const Options = struct {
    context: usize = 4096,
    threads: usize = 1,
    /// Everything as f32, to prove the fast paths against.
    exact: bool = false,
};

/// Keep it static: it does not move once open.
pub const Engine = struct {
    model: model.Model = undefined,
    text: Text = .{},
    chat: chat.State = .{},
    decoder: Decoder = undefined,
    pool: Pool = .{},
    head: page_region.Region = undefined,
    body: page_region.Region = undefined,
    maps: [model.most_parts]std.Io.File.MemoryMap = undefined,
    space: exported.Storage = undefined,
    rooms: exported.Storage = undefined,
    why: [300]u8 = undefined,

    /// What the model has read; its keys and values stand in memory.
    seen: [most_context]u32 = undefined,
    len: usize = 0,
    /// The next prompt may begin as what was read does.
    fresh: bool = false,
    /// Where to say how much of a prompt was still known.
    reused: ?*usize = null,

    pub const ends_thinking = true;

    /// `progress.at(fraction)` is called as it goes. On an error the second
    /// value says why.
    pub fn open(e: *Engine, io: std.Io, path: []const u8, options: Options, progress: anytype) error{LoadFailed}!void {
        e.load(io, path, options, progress) catch |err| {
            const why: []const u8 = switch (err) {
                error.Unsupported => e.model.why,
                error.Damaged => "the model file is damaged or not complete",
                error.NotEnoughMemory, error.WorkspaceFull, error.MemoryReservationFailed => std.fmt.bufPrint(&e.why, "there is not enough memory for this model with a context of {d} tokens", .{options.context}) catch unreachable,
                error.FileNotFound => "the model file is not there",
                else => std.fmt.bufPrint(&e.why, "the model file can not be read: {s}", .{@errorName(err)}) catch unreachable,
            };
            e.model.why = why;
            return error.LoadFailed;
        };
    }
    pub fn problem(e: *const Engine) []const u8 {
        return e.model.why;
    }

    fn load(e: *Engine, io: std.Io, path: []const u8, options: Options, progress: anytype) !void {
        const m = &e.model;
        m.why = "";
        e.head = try page_region.reserve(192 << 20);
        e.space = .init(e.head.bytes);
        e.maps[0] = try map(io, path);
        try m.open(&e.space, e.maps[0].memory);
        const parts = m.partsWanted();
        const tail = "-00001-of-00001.gguf";
        if (parts > model.most_parts or parts > 1 and (path.len < tail.len or !std.mem.eql(u8, path[path.len - tail.len ..][0..10], tail[0..10])))
            return m.no("this is not the first of the model's {d} files", .{parts});
        for (1..parts) |i| {
            var name: [1024]u8 = undefined;
            const next = std.fmt.bufPrint(&name, "{s}-{d:0>5}{s}", .{ path[0 .. path.len - tail.len], i + 1, path[path.len - tail.len + 6 ..] }) catch return error.NameTooLong;
            e.maps[i] = map(io, next) catch |err| return if (err == error.FileNotFound) m.no("part {d} of the model's {d} files is missing", .{ i + 1, parts }) else err;
            try m.add(e.maps[i].memory);
        }
        try m.read();
        try e.text.open(m);
        if (m.vocabulary > most_vocabulary) return m.no("its vocabulary is larger than this engine holds", .{});
        const template = m.text("tokenizer.chat_template") orelse return m.no("the file has no chat template, so it is not known how to talk with this model", .{});
        e.chat.open(template, try e.space.take(u8, 6 * (4 << 20)));
        e.chat.begins = e.text.begins;
        if (e.text.bos) |id| e.chat.bos = e.text.texts[id];
        if (e.text.eos) |id| e.chat.eos = e.text.texts[id];

        const context = @min(options.context, @min(m.context, most_context));
        try e.pool.start(options.threads);
        e.body = try page_region.reserve(Decoder.bytesFor(m, context, e.pool.helpers + 1));
        e.rooms = .init(e.body.bytes);
        try e.decoder.open(m, &e.pool, context, &e.rooms);
        e.decoder.engine.exact = options.exact;

        // Every page of the weights is read once, so that the first answer
        // does not wait for the disk.
        var total: usize = 0;
        for (m.parts[0..m.part_count]) |p| total += p.len;
        var done: usize = 0;
        for (m.parts[0..m.part_count]) |p| {
            var at: usize = 0;
            while (at < p.len) {
                const now = p[at..@min(p.len, at + (64 << 20))];
                const touch: Touch = .{ .bytes = now };
                e.pool.each((now.len + Touch.step - 1) / Touch.step, &touch);
                at += now.len;
                done += now.len;
                try progress.at(@as(f32, @floatFromInt(done)) / @as(f32, @floatFromInt(total)));
            }
        }
        e.len = 0;
        e.fresh = false;
    }
    pub fn close(e: *Engine, io: std.Io) void {
        e.pool.stop();
        for (e.maps[0..e.model.part_count]) |*x| x.destroy(io);
        e.body.close();
        e.head.close();
    }
    fn map(io: std.Io, path: []const u8) !std.Io.File.MemoryMap {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = try file.length(io);
        if (size == 0) return error.Damaged;
        // Without `populate` Windows refuses, and all of the file would be
        // read into the heap instead.
        return file.createMemoryMap(io, .{ .len = @intCast(size), .protection = .{ .read = true, .write = false }, .populate = true });
    }
    const Touch = struct {
        const step = 1 << 20;
        bytes: []const u8,
        pub fn run(s: *const Touch, part: usize) void {
            const all = s.bytes[part * step .. @min(s.bytes.len, (part + 1) * step)];
            var i: usize = 0;
            while (i < all.len) : (i += 4096) std.mem.doNotOptimizeAway(all[i]);
        }
    };

    // ── The backend ─────────────────────────────────────────────────────

    /// The memory stays, in case the next prompt begins the same way.
    pub fn reset(e: *Engine) !void {
        e.fresh = true;
    }
    /// `control`: a pointer and a function that says when to stop.
    pub fn prefill(e: *Engine, rest: []const u32, control: anytype) !Chunk {
        if (e.fresh) {
            e.fresh = false;
            const most = @min(e.len, rest.len - 1);
            e.len = std.mem.findDiff(u32, e.seen[0..most], rest[0..most]) orelse most;
            if (e.reused) |r| r.* = e.len;
            if (e.len > 0) return .{ .read = e.len };
        }
        const some = rest[0..@min(rest.len, batch)];
        const Stop = struct {
            control: @TypeOf(control),
            pub fn now(s: @This()) bool {
                return s.control.call(s.control.context, 0);
            }
        };
        try e.decoder.read(some, e.len, Stop{ .control = control }, null);
        e.keep(some);
        return .{ .read = some.len, .token = e.likeliest() };
    }
    pub fn advance(e: *Engine, history: []const u32, _: usize, _: bool) !Step {
        const last = history[history.len - 1 ..];
        try e.decoder.read(last, e.len, Never{}, null);
        e.keep(last);
        return .{ .next = e.likeliest() };
    }
    pub fn logits(e: *Engine) ![]const f32 {
        return e.decoder.logits;
    }
    fn keep(e: *Engine, tokens: []const u32) void {
        @memcpy(e.seen[e.len..][0..tokens.len], tokens);
        e.len += tokens.len;
    }
    /// The server knows one token that ends an answer: the scores of all of
    /// them go to the first.
    fn likeliest(e: *Engine) u32 {
        const all = e.decoder.logits;
        const ends = e.text.ends[0..e.text.end_count];
        for (ends[1..]) |id| {
            all[ends[0]] = @max(all[ends[0]], all[id]);
            all[id] = -1e30;
        }
        return @intCast(std.mem.findMax(f32, all[0..e.text.texts.len]));
    }
};
pub const Chunk = struct { read: usize, token: u32 = 0 };
pub const Step = struct { accepted: [2]u32 = undefined, count: usize = 0, next: u32 };
pub const Never = struct {
    pub fn now(_: Never) bool {
        return false;
    }
};

pub const Codec = struct {
    text: *Text,
    pub const chat = @import("chat.sig");

    pub fn encode(c: *Codec, text: []const u8, out: []u32) !usize {
        c.text.first = true;
        return c.text.encode(text, out);
    }
    pub fn addedAt(c: *const Codec, text: []const u8) ?@import("text.sig").Added {
        return c.text.addedAt(text);
    }
    /// The server asks for the tokens that end an answer by Qwen's names.
    pub fn special(c: *const Codec, _: []const u8) ?u32 {
        return c.text.ends[0];
    }
    pub fn decode(c: *Codec, id: u32, out: []u8) ![]const u8 {
        return c.text.decode(id, out);
    }
    pub fn size(c: *const Codec) usize {
        return c.text.texts.len;
    }
};
