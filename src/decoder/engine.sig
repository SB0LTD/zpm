//! A loaded model: opening it with all that was asked for, and reading and
//! writing tokens in one or more conversations at once.
const std = @import("std");
const builtin = @import("builtin");
const exported = @import("model_export");
const page_region = @import("page_region");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const Text = @import("text.sig").Text;
const decoder = @import("decoder.sig");
const Decoder = decoder.Decoder;
const adapter = @import("adapter.sig");
const kept = @import("kept.sig");
const Shelf = @import("shelf.sig").Shelf;
const card = @import("card.sig");
pub const chat = @import("chat.sig");

pub const most_context = 1 << 18;
pub const most_vocabulary = (1 << 18) + 1024;
pub const most_slots = 64;
pub const most_adapters = adapter.most;

pub const Options = struct {
    context: usize = 4096,
    threads: usize = 1,
    /// Everything as f32, to prove the fast paths against.
    exact: bool = false,
    /// Bytes of the card's memory that may be taken; 0 leaves it alone.
    card: u64 = std.math.maxInt(u64),
    /// Layers that may go there.
    card_layers: usize = std.math.maxInt(usize),
    /// Conversations at once; each has all of `context`.
    slots: usize = 1,
    /// Numbers of the memory of what was read.
    kind: kept.Kind = .f16,
    /// Tokens of a prompt read at once.
    batch: usize = card.batch,
    /// Takes the place of the template in the model's file.
    template: ?[]const u8 = null,
    adapters: []const Given = &.{},
    weights: Weights = .mapped,
    /// Where to keep conversations, and how many bytes of them.
    shelf: ?[]const u8 = null,
    shelf_bytes: u64 = 10 << 30,

    pub const Given = struct { path: []const u8, strength: f32 = 1 };
    /// Only those that the processor multiplies with: the file's own pages,
    /// a copy of them, or the pages held so that they are never put aside.
    pub const Weights = enum { mapped, read, locked };
};

/// Keep it static: it does not move once open.
pub const Engine = struct {
    model: model.Model = undefined,
    text: Text = .{},
    chat: chat.State = .{},
    decoder: Decoder = undefined,
    card: card.Part = .{},
    pool: Pool = .{},
    head: page_region.Region = undefined,
    body: page_region.Region = undefined,
    maps: [model.most_parts]std.Io.File.MemoryMap = undefined,
    space: exported.Storage = undefined,
    rooms: exported.Storage = undefined,
    why: [500]u8 = undefined,
    why_len: usize = 0,

    adapters: [adapter.most]adapter.Adapter = @splat(.{}),
    adapter_count: usize = 0,
    own_weights: page_region.Region = .{},
    /// Bytes of weights that could not be held in memory.
    not_locked: usize = 0,
    shelf: ?Shelf = null,
    /// Tells the model, its memory's form and its places from others.
    print: u64 = 0,
    rows: [card.batch]decoder.Row = undefined,

    /// `progress.at(fraction)` is called as it goes. On an error the second
    /// value says why.
    pub fn open(e: *Engine, io: std.Io, path: []const u8, options: Options, progress: anytype) error{LoadFailed}!void {
        e.load(io, path, options, progress) catch |err| {
            const why: []const u8 = switch (err) {
                error.Unsupported => e.model.why,
                error.Damaged => "the model file is damaged or not complete",
                error.WrongTemplate => e.why[0..e.why_len],
                error.NotEnoughMemory, error.WorkspaceFull, error.MemoryReservationFailed => std.fmt.bufPrint(&e.why, "there is not enough memory for this model with {d} conversation(s) of {d} tokens", .{ options.slots, options.context }) catch unreachable,
                error.FileNotFound => "the model file is not there",
                error.CardFailed, error.CardFull => std.fmt.bufPrint(&e.why, "the graphics card failed: {s}", .{e.card.card.trouble()}) catch "the graphics card failed",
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
        try m.read(options.context);
        try e.text.open(m);
        if (m.vocabulary > most_vocabulary) return m.no("its vocabulary is larger than this engine holds", .{});
        const template = options.template orelse m.text("tokenizer.chat_template") orelse return m.no("the file has no chat template, so it is not known how to talk with this model", .{});
        e.chat.open(template, try e.space.take(u8, 6 * (4 << 20)));
        e.chat.begins = e.text.begins;
        if (e.text.bos) |id| e.chat.bos = e.text.texts[id];
        if (e.text.eos) |id| e.chat.eos = e.text.texts[id];
        if (options.template != null) if (e.chat.wrong(&e.why)) |why| {
            e.why_len = why.len;
            return error.WrongTemplate;
        };
        for (options.adapters, 0..) |given, i| {
            try e.adapters[i].open(m, i, io, given.path, given.strength);
            e.adapter_count = i + 1;
        }

        const plan: decoder.Plan = .{
            .context = @min(options.context, @min(m.context, most_context)),
            .slots = std.math.clamp(options.slots, 1, most_slots),
            .kind = options.kind,
            .batch = @max(1, options.batch),
        };
        try e.pool.start(options.threads);
        if (options.card > 0 and options.card_layers > 0 and !options.exact) try e.card.open(m, plan, options.card, options.card_layers, &e.space);
        errdefer e.card.close();
        e.body = try page_region.reserve(Decoder.bytesFor(m, &e.card, plan, e.pool.helpers + 1));
        e.rooms = .init(e.body.bytes);
        try e.decoder.open(m, &e.card, &e.pool, plan, &e.rooms);
        e.decoder.engine.exact = options.exact;

        // Every page that the processor needs is read once, so that the first
        // answer does not wait for the disk.
        const Counted = struct {
            to: @TypeOf(progress),
            total: u64,
            done: u64 = 0,
            pub fn more(c: *@This(), bytes: u64) !void {
                c.done += bytes;
                try c.to.at(@floatCast(@as(f64, @floatFromInt(c.done)) / @as(f64, @floatFromInt(c.total))));
            }
        };
        const own = m.layers[0..e.decoder.own];
        const head: []const u8 = if (e.card.m != null or m.out.bytes.ptr == m.words.bytes.ptr) "" else m.out.bytes;
        var counted: Counted = .{ .to = progress, .total = e.card.weightBytes() + m.words.bytes.len + head.len };
        for (own) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) counted.total += @field(l, name).bytes.len;
        };
        try e.touch(m.words.bytes, &counted);
        try e.touch(head, &counted);
        for (own) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) try e.touch(@field(l, name).bytes, &counted);
        };
        if (e.card.m != null) {
            var room = try page_region.reserve(card.Part.staging);
            defer room.close();
            try e.card.load(&e.pool, room.bytes, &counted);
        }
        for (e.decoder.strengths) |*all| all.* = e.usual();
        e.print = e.fingerprint(options.exact);
        try e.settle(options.weights);
        if (options.shelf) |folder| {
            e.shelf = .{ .folder = folder, .limit = options.shelf_bytes, .io = io };
            if (!e.shelf.?.ready()) return m.no("the folder for kept conversations can not be used: {s}", .{folder[0..@min(folder.len, 160)]});
        }
    }
    /// What a conversation gets of each adapter unless it says.
    pub fn usual(e: *const Engine) decoder.Strengths {
        var all: decoder.Strengths = @splat(0);
        for (all[0..e.adapter_count], e.adapters[0..e.adapter_count]) |*to, *a| to.* = a.strength;
        return all;
    }
    fn fingerprint(e: *const Engine, exact: bool) u64 {
        const m = &e.model;
        var h = std.hash.Wyhash.hash(@backingInt(e.decoder.plan.kind), m.family.name);
        for ([_]usize{ m.width, m.layers.len, m.heads, m.groups, m.head, m.vocabulary, @intFromBool(exact) }) |x| h = std.hash.Wyhash.hash(h, std.mem.asBytes(&x));
        for (m.turns) |all| h = std.hash.Wyhash.hash(h, std.mem.sliceAsBytes(all));
        // A little of each matrix tells one training from another.
        for (m.layers) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) h = std.hash.Wyhash.hash(h, @field(l, name).bytes[0..@min(4096, @field(l, name).bytes.len)]);
        };
        return h;
    }
    /// That of the memory of a conversation with these adapters.
    pub fn printOf(e: *const Engine, strengths: *const decoder.Strengths) u64 {
        var h = e.print;
        for (strengths[0..e.adapter_count], e.adapters[0..e.adapter_count]) |x, *a| {
            if (x != 0) h = std.hash.Wyhash.hash(h ^ a.print, std.mem.asBytes(&x));
        }
        return h;
    }

    /// A type of the processor's weights that is slow there.
    pub fn slowType(e: *const Engine) ?[]const u8 {
        for (e.model.layers[0..e.decoder.own]) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) {
                const w = &@field(l, name);
                if (w.out > 0 and @import("rows.sig").Engine.slow(w)) return w.type.label();
            }
        };
        return null;
    }

    /// Lets go of the pages that went to the card, and copies or holds those
    /// that the processor needs.
    fn settle(e: *Engine, how: Options.Weights) !void {
        const m = &e.model;
        const tied = m.out.bytes.ptr == m.words.bytes.ptr;
        for (m.layers[e.decoder.own..]) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) release(@field(l, name).bytes);
        };
        if (e.card.m != null and !tied) release(m.out.bytes);
        if (how == .mapped) return;
        const list = try e.space.take(*[]const u8, 2 + e.decoder.own * @typeInfo(model.Layer).@"struct".field_names.len);
        list[0] = &m.words.bytes;
        var n: usize = 1;
        if (e.card.m == null and !tied) {
            list[1] = &m.out.bytes;
            n = 2;
        }
        for (m.layers[0..e.decoder.own]) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix and @field(l, name).bytes.len > 0) {
                list[n] = &@field(l, name).bytes;
                n += 1;
            }
        };
        var all: usize = 0;
        for (list[0..n]) |x| all += std.mem.alignForward(usize, x.len, 64);
        if (how == .locked) {
            e.not_locked = all;
            if (builtin.os.tag != .windows) return;
            // A program may hold as much as its least working set.
            var least: usize = 0;
            var most: usize = 0;
            const me = GetCurrentProcess();
            if (GetProcessWorkingSetSize(me, &least, &most) != 0) _ = SetProcessWorkingSetSize(me, least + all + (64 << 20), @max(most, least + all + (512 << 20)));
            e.not_locked = 0;
            for (list[0..n]) |x| if (VirtualLock(x.ptr, x.len) == 0) {
                e.not_locked += x.len;
            };
            return;
        }
        e.own_weights = try page_region.reserve(all);
        var at: usize = 0;
        for (list[0..n]) |x| {
            const to = e.own_weights.bytes[at..][0..x.len];
            const copy: Copy = .{ .to = to, .from = x.* };
            e.pool.each((to.len + Touch.step - 1) / Touch.step, &copy);
            release(x.*);
            x.* = to;
            at += std.mem.alignForward(usize, x.len, 64);
        }
        if (tied) m.out.bytes = m.words.bytes;
    }
    const Copy = struct {
        to: []u8,
        from: []const u8,
        pub fn run(c: *const Copy, part: usize) void {
            const at = part * Touch.step;
            const n = @min(Touch.step, c.to.len - at);
            @memcpy(c.to[at..][0..n], c.from[at..][0..n]);
        }
    };
    /// The pages stay in the file, and in memory only while nobody else wants
    /// the room.
    fn release(bytes: []const u8) void {
        // Unlocking what was never locked takes it out of the working set.
        if (builtin.os.tag == .windows and bytes.len > 0) _ = VirtualUnlock(bytes.ptr, bytes.len);
    }
    extern "kernel32" fn VirtualLock(*const anyopaque, usize) callconv(.winapi) c_int;
    extern "kernel32" fn VirtualUnlock(*const anyopaque, usize) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
    extern "kernel32" fn GetProcessWorkingSetSize(*anyopaque, *usize, *usize) callconv(.winapi) c_int;
    extern "kernel32" fn SetProcessWorkingSetSize(*anyopaque, usize, usize) callconv(.winapi) c_int;
    pub fn close(e: *Engine, io: std.Io) void {
        e.pool.stop();
        e.card.close();
        for (e.adapters[0..e.adapter_count]) |*a| a.close(io);
        e.own_weights.close();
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
    fn touch(e: *Engine, bytes: []const u8, counted: anytype) !void {
        var at: usize = 0;
        while (at < bytes.len) {
            const now = bytes[at..@min(bytes.len, at + (64 << 20))];
            const part: Touch = .{ .bytes = now };
            e.pool.each((now.len + Touch.step - 1) / Touch.step, &part);
            at += now.len;
            try counted.more(now.len);
        }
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

    /// Reads a part of a prompt: at most `decoder.batch` tokens, the first of
    /// them at place `at`.
    pub fn read(e: *Engine, slot: usize, tokens: []const u32, at: usize, stop: anytype) !void {
        for (e.rows[0..tokens.len], 0..) |*row, i| row.* = .{ .slot = @intCast(slot), .place = @intCast(at + i) };
        try e.decoder.read(.{ .tokens = tokens, .rows = e.rows[0..tokens.len], .prompt = true, .scores = .none }, stop);
    }
    /// One more token in each of some conversations; `scores` then has a line
    /// for each. The last token of a prompt is read so too: a prompt read anew
    /// and one that was kept then give the same scores, and with them the
    /// same answer for a seed.
    pub fn write(e: *Engine, tokens: []const u32, rows: []const decoder.Row) !void {
        try e.decoder.read(.{ .tokens = tokens, .rows = rows }, Never{});
    }
    /// The scores of all tokens that end an answer go to the first of them.
    pub fn scores(e: *Engine, row: usize) []f32 {
        const all = e.decoder.logits[row * e.model.vocabulary ..][0..e.text.texts.len];
        const ends = e.text.ends[0..e.text.end_count];
        for (ends[1..]) |id| {
            all[ends[0]] = @max(all[ends[0]], all[id]);
            all[id] = -1e30;
        }
        return all;
    }
};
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
