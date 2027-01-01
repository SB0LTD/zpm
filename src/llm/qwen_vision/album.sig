//! The pictures of a conversation, as an engine keeps them between turns.
//!
//! A picture is known by the SHA-256 of its file and gets token numbers of
//! its own, above every vocabulary: comparing two prompts token by token
//! then compares their pictures too. Its embeddings are made when a prompt
//! first needs them, by the tower on threads of its own, and kept while
//! there is room.
//!
//! No memory is taken before the first picture comes. Large blocks come
//! straight from the system and go back to it.
const std = @import("std");
const picture = @import("picture");
const resize = @import("resize_bicubic");
const pages = @import("page_region");
const worker = @import("worker_thread");
const grid = @import("grid.sig");
const tower = @import("tower.sig");
const crew = @import("crew.sig");

/// Pictures in one request, and known at a time.
pub const max_pictures = 32;
pub const max_file = 64 << 20;
/// Tokens a picture can have here: the row's part of a token number.
pub const max_tokens = 1 << row_bits;
const row_bits = 12;
const serial_bits = 31 - row_bits;

/// Whether a token stands for a part of a picture.
pub fn isPicture(token: u32) bool {
    return token >> 31 != 0;
}

pub const Error = picture.Error || error{
    /// One side more than 200 times the other.
    TooThin,
    TooManyPictures,
    OutOfMemory,
    Cancelled,
    ThreadFailed,
};

pub const Entry = struct {
    /// Its first token; the rest count up from it.
    first: u32,
    size: grid.Size,
};

/// The size that a picture file is given when it may have so many tokens.
pub fn sizeOf(file: []const u8, tokens: usize) Error!grid.Size {
    const p = try picture.examine(file);
    return sized(&p, tokens);
}
fn sized(p: *const picture.Picture, tokens: usize) Error!grid.Size {
    const size = grid.fit(p.width(), p.height(), tokens * grid.cell * grid.cell) orelse return error.TooThin;
    // The smallest size of a very thin picture can be past the limit.
    return if (size.tokens() > @min(tokens, max_tokens)) error.TooThin else size;
}
/// The file's picture upright, on white, and at that size.
pub fn pixelsOf(file: []const u8, tokens: usize, pixels: *pages.Region) Error!grid.Size {
    const p = try picture.examine(file);
    const size = try sized(&p, tokens);
    const own = std.mem.alignForward(usize, p.work_bytes, 64);
    const same = size.width == p.width() and size.height == p.height();
    var work = pages.reserve(own + if (same) 0 else resize.workBytes(p.width(), p.height(), size.width, size.height)) catch return error.OutOfMemory;
    defer work.close();
    const rgb = try picture.decode(file, &p, @alignCast(work.bytes));
    pixels.* = pages.reserve(size.width * size.height * 3) catch return error.OutOfMemory;
    errdefer pixels.close();
    if (same) @memcpy(pixels.bytes, rgb) else try resize.resize(rgb, p.width(), p.height(), pixels.bytes, size.width, size.height, @alignCast(work.bytes[own..]));
    return size;
}

/// Asked now and then while the tower works; true: give up.
pub const Stop = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) bool,
};

const Slot = struct {
    hash: [32]u8 = @splat(0),
    serial: u32 = 0,
    size: grid.Size = .{ .width = 0, .height = 0 },
    /// The request that last had it; 0: the slot is free.
    seen: u64 = 0,
    pixels: pages.Region = .{},
    rows: pages.Region = .{},

    fn drop(self: *Slot) void {
        self.pixels.close();
        self.rows.close();
        self.* = .{};
    }
};

pub const Album = struct {
    weights: *const tower.Weights,
    /// Most tokens of one picture.
    tokens: usize,
    /// Tokens' embeddings kept in all: at least a whole context.
    rows: usize,
    threads: usize,
    slots: [max_pictures]Slot = @splat(.{}),
    request: u64 = 0,
    serial: u32 = 0,
    /// What the last tower run took, for the log.
    last_ms: u64 = 0,

    pub fn close(self: *Album) void {
        for (&self.slots) |*slot| slot.drop();
    }

    /// A new request: pictures of earlier ones may make room from here on.
    pub fn begin(self: *Album) void {
        self.request += 1;
    }

    /// Take a picture file in. Its tokens are the same as last time when
    /// its bytes are.
    pub fn add(self: *Album, file: []const u8) Error!Entry {
        if (file.len > max_file) return error.TooLarge;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(file, &hash, .{});
        const slot = self.find(&hash) orelse blk: {
            const free = self.oldest() orelse return error.TooManyPictures;
            free.drop();
            break :blk free;
        };
        if (slot.pixels.bytes.len == 0 and slot.rows.bytes.len == 0) {
            // A failure leaves a known picture its number, and a new one none.
            const size = try pixelsOf(file, self.tokens, &slot.pixels);
            if (slot.seen == 0) {
                self.serial = (self.serial + 1) % (1 << serial_bits);
                slot.serial = self.serial;
                slot.hash = hash;
                slot.size = size;
            }
        }
        slot.seen = self.request;
        return .{ .first = (1 << 31) | (slot.serial << row_bits), .size = slot.size };
    }

    fn find(self: *Album, hash: *const [32]u8) ?*Slot {
        for (&self.slots) |*slot| if (slot.seen != 0 and std.mem.eql(u8, &slot.hash, hash)) return slot;
        return null;
    }

    /// The slot unused longest, but none of this request's.
    fn oldest(self: *Album) ?*Slot {
        var out: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot.seen == self.request) continue;
            if (out == null or slot.seen < out.?.seen) out = slot;
        }
        return out;
    }

    fn slotOf(self: *const Album, token: u32) ?*const Slot {
        if (!isPicture(token)) return null;
        const serial = (token >> row_bits) & ((1 << serial_bits) - 1);
        for (&self.slots) |*slot| if (slot.seen != 0 and slot.serial == serial) return slot;
        return null;
    }

    pub const Place = struct { size: grid.Size, index: usize };
    pub fn place(self: *const Album, token: u32) ?Place {
        const slot = self.slotOf(token) orelse return null;
        const index = token & ((1 << row_bits) - 1);
        return if (index < slot.size.tokens()) .{ .size = slot.size, .index = index } else null;
    }

    /// The embedding a picture token stands for, once `prepare` made it.
    pub fn row(self: *const Album, token: u32) ?[]const f32 {
        const slot = self.slotOf(token) orelse return null;
        const width = self.weights.out_width;
        const all: []const f32 = @ptrCast(@as([]align(4) const u8, @alignCast(slot.rows.bytes)));
        const index: usize = token & ((1 << row_bits) - 1);
        return if (all.len / width > index) all[index * width ..][0..width] else null;
    }

    /// Make the embeddings `prompt` needs and nobody has.
    pub fn prepare(self: *Album, prompt: []const u32, stop: Stop) Error!void {
        for (prompt) |token| {
            const slot = @constCast(self.slotOf(token) orelse continue);
            if (slot.rows.bytes.len != 0) continue;
            self.makeRoom(slot.size.tokens());
            try self.look(slot, stop);
            slot.pixels.close();
        }
    }

    fn makeRoom(self: *Album, needed: usize) void {
        while (true) {
            var held: usize = 0;
            var old: ?*Slot = null;
            for (&self.slots) |*slot| {
                if (slot.rows.bytes.len == 0) continue;
                held += slot.size.tokens();
                if (slot.seen != self.request and (old == null or slot.seen < old.?.seen)) old = slot;
            }
            if (held + needed <= self.rows) return;
            (old orelse return).rows.close();
        }
    }

    const Job = struct {
        album: *const Album,
        slot: *const Slot,
        crew: crew.Crew = .{},
        work: []align(64) u8,
        out: []f32,
        failure: ?anyerror = null,
        finished: std.atomic.Value(u32) = .init(0),

        fn main(raw: ?*anyopaque) void {
            const self: *Job = @ptrCast(@alignCast(raw.?));
            crew.lowerPriority();
            self.lead() catch |err| {
                self.failure = err;
            };
            self.finished.store(1, .release);
            worker.wakeAll(&self.finished);
        }
        fn lead(self: *Job) !void {
            try self.crew.start(self.album.threads);
            defer self.crew.stop();
            try tower.run(self.album.weights, self.crew.hands(), self.slot.pixels.bytes, self.slot.size, self.work, self.out);
        }
    };

    fn look(self: *Album, slot: *Slot, stop: Stop) Error!void {
        const tokens = slot.size.tokens();
        var work = pages.reserve(tower.workBytes(self.weights.shape, tokens, self.threads)) catch return error.OutOfMemory;
        defer work.close();
        var out = pages.reserve(tokens * self.weights.out_width * @sizeOf(f32)) catch return error.OutOfMemory;
        errdefer out.close();
        var job: Job = .{ .album = self, .slot = slot, .work = @alignCast(work.bytes), .out = @ptrCast(@as([]align(4) u8, @alignCast(out.bytes))) };
        var thread: worker.Thread = .{};
        thread.start(&Job.main, &job) catch return error.ThreadFailed;
        while (job.finished.load(.acquire) == 0) {
            if (!job.crew.stopped() and stop.call(stop.context)) job.crew.cancelled.store(true, .monotonic);
            worker.waitForChange(&job.finished, 0, 20);
        }
        thread.join() catch return error.ThreadFailed;
        if (job.failure) |err| return if (err == error.Cancelled) error.Cancelled else error.ThreadFailed;
        slot.rows = out;
    }
};

/// Where the tokens of a conversation stand, one after another
/// (`get_rope_index`): text moves on by one on all three axes, a picture
/// spreads over its rows and columns, and the text after it goes on past
/// the larger of the two.
pub const Flow = struct {
    next: usize = 0,
    start: usize = 0,

    pub fn text(self: *Flow) [3]i32 {
        defer self.next += 1;
        return @splat(@intCast(self.next));
    }
    pub fn part(self: *Flow, at: Album.Place) [3]i32 {
        if (at.index == 0) self.start = self.next;
        if (at.index + 1 == at.size.tokens()) self.next = self.start + at.size.extent();
        return grid.position(self.start, at.size.across(), at.index);
    }
};

test "a picture between two words" {
    var flow: Flow = .{};
    const size: grid.Size = .{ .width = 96, .height = 64 };
    try std.testing.expectEqual([3]i32{ 0, 0, 0 }, flow.text());
    try std.testing.expectEqual([3]i32{ 1, 1, 1 }, flow.part(.{ .size = size, .index = 0 }));
    try std.testing.expectEqual([3]i32{ 1, 1, 3 }, flow.part(.{ .size = size, .index = 2 }));
    try std.testing.expectEqual([3]i32{ 1, 2, 3 }, flow.part(.{ .size = size, .index = 5 }));
    try std.testing.expectEqual([3]i32{ 4, 4, 4 }, flow.text());
}
