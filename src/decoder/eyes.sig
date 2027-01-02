//! Seeing: pictures become rows of numbers that Qwen3.5 reads in the place of
//! words. That part of the model comes in a GGUF of its own (mmproj), whose
//! network is in src/llm/qwen_vision: it works on the processor, with the
//! threads that the chat model has too.
//!
//! Only the file's header is read at the start. A picture's pixels are kept
//! while it may be needed, and its rows are made when they are read.
const std = @import("std");
const builtin = @import("builtin");
const page_region = @import("page_region");
const gguf = @import("gguf");
const vision = @import("qwen_vision");
const Pool = @import("task_pool").Pool;
const Picture = @import("engine_protocol").Picture;
const Engine = @import("engine.sig").Engine;
pub const Size = vision.grid.Size;

/// Pictures known at a time: those of several conversations.
pub const most = 64;
pub const least_tokens = 64;
pub const most_tokens = vision.album.max_tokens;

/// By what the file holds: prompts that are compared token by token are then
/// compared in what was seen too, also with those on the disk.
pub fn tokenOf(hash: u64, row: usize) u32 {
    const at: u64 = row;
    return (1 << 31) | @as(u32, @truncate(std.hash.Wyhash.hash(hash, std.mem.asBytes(&at))));
}

/// A picture of a conversation, and where its rows stand; `at` 0: left out.
pub const Seen = struct {
    hash: u64 = 0,
    size: Size = .{ .width = 0, .height = 0 },
    at: usize = 0,
};

/// Time, row and column by which the token at `place` turns. Text moves on by
/// one in all three. A picture spreads over its rows and columns, and what
/// comes after it goes on past the larger of the two: so much less than its
/// tokens. This follows from the conversation's tokens alone, which tell
/// pictures of different sizes apart; so nothing of it has to be kept with
/// states that are copied, cut back or put on the disk.
pub fn spotOf(pictures: []const Seen, place: usize) [3]i32 {
    for (pictures) |*p| {
        if (p.at > 0 and place >= p.at and place < p.at + p.size.tokens())
            return vision.grid.position(p.at - saved(pictures, p.at), p.size.across(), place - p.at);
    }
    return @splat(@intCast(place - saved(pictures, place)));
}
fn saved(pictures: []const Seen, place: usize) usize {
    var n: usize = 0;
    for (pictures) |*p| {
        if (p.at > 0 and p.at + p.size.tokens() <= place) n += p.size.tokens() - p.size.extent();
    }
    return n;
}

/// Asked between two layers, on the caller's thread; true: give up.
pub const Stop = struct {
    context: *anyopaque,
    asked: *const fn (*anyopaque) bool,
};

const Known = struct {
    hash: u64 = 0,
    size: Size = .{ .width = 0, .height = 0 },
    /// 0: free.
    used: u64 = 0,
    needed: bool = false,
    /// Its rows are being made.
    busy: bool = false,
    pixels: page_region.Region = .{},
    rows: page_region.Region = .{},

    fn drop(p: *Known) void {
        p.pixels.close();
        p.rows.close();
        p.* = .{};
    }
};

/// The pool's threads for the network, each with a number of its own.
const Team = struct {
    pool: *Pool,
    stop: Stop,
    taken: std.atomic.Value(u32) = .init(0),

    fn hands(t: *Team) vision.Hands {
        return .{ .owner = t, .count = t.pool.helpers, .share = &share, .asked = &asked };
    }
    fn asked(raw: *anyopaque) bool {
        const t: *Team = @ptrCast(@alignCast(raw));
        return t.stop.asked(t.stop.context);
    }
    fn share(raw: *anyopaque, parts: usize, context: *const anyopaque, call: vision.Call) void {
        const t: *Team = @ptrCast(@alignCast(raw));
        t.pool.each(parts, &Job{ .team = t, .context = context, .call = call });
    }
    const Job = struct {
        team: *Team,
        context: *const anyopaque,
        call: vision.Call,
        pub fn run(j: *const Job, part: usize) void {
            var slot: u5 = 0;
            while (j.team.taken.bitSet(slot, .acquire) == 1) slot = @intCast((@as(usize, slot) + 1) % (j.team.pool.helpers + 1));
            defer _ = j.team.taken.bitReset(slot, .release);
            j.call(j.context, part, slot);
        }
    };
};

pub const AddError = vision.album.Error || error{ Unreadable, TooMany };

/// Keep it static: some hundred kilobytes. `open` fills all of it.
pub const Eyes = struct {
    io: std.Io,
    pool: *Pool,
    map: ?std.Io.File.MemoryMap,
    bytes: []const u8,
    weights: vision.tower.Weights,
    index: vision.tower.Weights.Index,
    /// Most tokens of one picture, and of all whose rows are kept.
    tokens: usize,
    kept: usize,
    pictures: [most]Known,
    clock: u64,
    /// Why `open` failed.
    why: [260]u8,
    why_len: usize,
    /// A file that was found did not suit: `problem` says of the last why.
    passed: bool,

    pub const Options = struct {
        /// The vision file; null: the one beside the model, if there is one.
        path: ?[]const u8 = null,
        off: bool = false,
        /// Most tokens of a picture; 0: a quarter of the context, at most
        /// 1,024, which is a picture of 1024 by 1024.
        tokens: usize = 0,
    };

    pub fn problem(e: *const Eyes) []const u8 {
        return e.why[0..e.why_len];
    }
    fn no(e: *Eyes, comptime format: []const u8, args: anytype) error{Unsupported} {
        e.why_len = (std.fmt.bufPrint(&e.why, format, args) catch (std.fmt.bufPrint(&e.why, "it can not be used", .{}) catch unreachable)).len;
        return error.Unsupported;
    }

    /// For a model whose rows are `width` long. A file that was named must
    /// suit it; one that was only found and does not is passed over, and the
    /// log says so. False: there is none.
    pub fn open(e: *Eyes, io: std.Io, pool: *Pool, model: []const u8, is_folder: bool, options: Options, width: usize, context: usize) error{Unsupported}!bool {
        e.io = io;
        e.pool = pool;
        e.map = null;
        e.bytes = "";
        e.pictures = @splat(.{});
        e.clock = 0;
        e.why_len = 0;
        e.passed = false;
        e.tokens = if (options.tokens != 0) std.math.clamp(options.tokens, least_tokens, most_tokens) else std.math.clamp(context / 4, least_tokens, 1024);
        e.kept = @max(context, 2048);
        if (options.path) |path| {
            try e.take(path, width);
            return true;
        }
        return e.search(if (is_folder) model else std.fs.path.dirname(model) orelse ".", width);
    }
    fn search(e: *Eyes, folder: []const u8, width: usize) bool {
        var dir = std.Io.Dir.cwd().openDir(e.io, folder, .{ .iterate = true }) catch |err| {
            std.debug.print("decoder: the model's folder can not be searched for a vision file: {s}\n", .{@errorName(err)});
            return false;
        };
        defer dir.close(e.io);
        var names = dir.iterate();
        while (names.next(e.io) catch |err| {
            std.debug.print("decoder: the model's folder can not be searched for a vision file: {s}\n", .{@errorName(err)});
            return false;
        }) |entry| {
            if (!std.ascii.startsWithIgnoreCase(entry.name, "mmproj") or !std.ascii.endsWithIgnoreCase(entry.name, ".gguf")) continue;
            var b: [4096]u8 = undefined;
            const path = std.fmt.bufPrint(&b, "{s}/{s}", .{ folder, entry.name }) catch {
                std.debug.print("decoder: {s} is not used: its path is too long\n", .{entry.name});
                continue;
            };
            if (e.take(path, width)) |_| {
                std.debug.print("decoder: vision from {s}\n", .{entry.name});
                return true;
            } else |_| {
                // (kept for those who ask why it does not see)
                std.debug.print("decoder: {s} is not used: {s}\n", .{ entry.name, e.problem() });
                e.passed = true;
            }
        }
        return false;
    }
    fn take(e: *Eyes, path: []const u8, width: usize) error{Unsupported}!void {
        e.map = Engine.map(e.io, path) catch |err| return e.no("{s}", .{if (err == error.FileNotFound) "it is not there" else @errorName(err)});
        errdefer e.close();
        e.bytes = e.map.?.memory;
        e.weights.load(.{ .context = @ptrCast(&e.bytes), .size = e.bytes.len, .read_at = &readAt, .map_at = &mapAt }, &e.index) catch
            return e.no("it is not a vision file of Qwen3.5 (see {s})", .{e.weights.problem()});
        if (e.weights.out_width != width) return e.no("it belongs to another chat model: its rows have {d} numbers and this model's {d}", .{ e.weights.out_width, width });
    }
    fn readAt(context: *const anyopaque, offset: u64, out: []u8) bool {
        const bytes: *const []const u8 = @ptrCast(@alignCast(context));
        @memcpy(out, bytes.*[@intCast(offset)..][0..out.len]);
        return true;
    }
    fn mapAt(context: *const anyopaque, offset: u64, _: usize, _: usize) ?[*]const u8 {
        const bytes: *const []const u8 = @ptrCast(@alignCast(context));
        return bytes.*[@intCast(offset)..].ptr;
    }
    pub fn close(e: *Eyes) void {
        for (&e.pictures) |*p| p.drop();
        if (e.map) |*map| map.destroy(e.io);
        e.map = null;
        e.bytes = "";
    }
    /// What was read with other eyes is not the same conversation.
    pub fn print(e: *const Eyes, seed: u64) u64 {
        var h = seed;
        for ([_][]const u8{ e.weights.patch_bias.bytes, e.weights.first.weight.bytes, e.weights.second.weight.bytes }) |bytes| h = std.hash.Wyhash.hash(h, bytes[0..@min(4096, bytes.len)]);
        return h;
    }

    // ── Pictures ────────────────────────────────────────────────────────

    /// Before a request: what is not marked as needed after this may go.
    pub fn begin(e: *Eyes) void {
        for (&e.pictures) |*p| p.needed = false;
    }
    pub fn need(e: *Eyes, hash: u64) void {
        if (e.find(hash)) |p| p.needed = true;
    }
    fn find(e: *Eyes, hash: u64) ?*Known {
        for (&e.pictures) |*p| if (p.used != 0 and p.hash == hash) return p;
        return null;
    }

    /// Takes a picture file in: PNG, JPEG, WebP or BMP.
    pub fn add(e: *Eyes, source: Picture.Source) AddError!Seen {
        var file = switch (source) {
            .path => |path| try e.readFile(path),
            .data => |data| try decodeText(data),
        };
        defer file.close();
        return e.addFile(file.bytes);
    }
    fn addFile(e: *Eyes, file: []const u8) AddError!Seen {
        if (file.len > vision.album.max_file) return error.TooLarge;
        // The same file at another size is another row of tokens.
        const size = try vision.album.sizeOf(file, e.tokens);
        const hash = std.hash.Wyhash.hash((@as(u64, size.width) << 32) | size.height, file);
        e.clock += 1;
        const p = e.find(hash) orelse free: {
            var pixels: page_region.Region = .{};
            _ = try vision.album.pixelsOf(file, e.tokens, &pixels);
            const p = e.oldest() orelse {
                pixels.close();
                return error.TooMany;
            };
            p.drop();
            p.* = .{ .hash = hash, .size = size, .pixels = pixels };
            break :free p;
        };
        p.used = e.clock;
        p.needed = true;
        return .{ .hash = hash, .size = size };
    }
    /// A free one, or what was unused longest and nobody needs.
    fn oldest(e: *Eyes) ?*Known {
        var out: ?*Known = null;
        for (&e.pictures) |*p| {
            if (p.needed or p.busy) continue;
            if (out == null or p.used < out.?.used) out = p;
        }
        return out;
    }

    /// The rows of a picture that was added and is needed, all of them. They
    /// stay until the next call.
    pub fn rows(e: *Eyes, hash: u64, stop: Stop) error{ Cancelled, NotEnoughMemory, Lost }![]const f32 {
        const p = e.find(hash) orelse return error.Lost;
        e.clock += 1;
        p.used = e.clock;
        if (p.rows.bytes.len == 0) {
            const tokens = p.size.tokens();
            e.makeRoom(tokens);
            var work = page_region.reserve(vision.tower.workBytes(e.weights.shape, tokens, e.pool.helpers + 1)) catch return error.NotEnoughMemory;
            defer work.close();
            var out = page_region.reserve(tokens * e.weights.out_width * @sizeOf(f32)) catch return error.NotEnoughMemory;
            errdefer out.close();
            var team: Team = .{ .pool = e.pool, .stop = stop };
            // New requests may bring pictures meanwhile; this one stays.
            p.busy = true;
            defer p.busy = false;
            vision.tower.run(&e.weights, team.hands(), p.pixels.bytes, p.size, @alignCast(work.bytes), floats(out.bytes)) catch |err| return switch (err) {
                error.Cancelled => error.Cancelled,
                error.NoRoom => error.NotEnoughMemory,
                error.WrongVisionFile => error.Lost,
            };
            p.rows = out;
        }
        return floats(p.rows.bytes)[0 .. p.size.tokens() * e.weights.out_width];
    }
    fn floats(bytes: []u8) []f32 {
        return @ptrCast(@as([]align(4) u8, @alignCast(bytes[0 .. bytes.len / 4 * 4])));
    }
    /// Rows used longest ago go; they can be made again.
    fn makeRoom(e: *Eyes, more: usize) void {
        while (true) {
            var held: usize = more;
            var old: ?*Known = null;
            for (&e.pictures) |*p| {
                if (p.rows.bytes.len == 0) continue;
                held += p.size.tokens();
                if (old == null or p.used < old.?.used) old = p;
            }
            if (held <= e.kept) return;
            (old orelse return).rows.close();
        }
    }

    // ── Files ───────────────────────────────────────────────────────────

    fn readFile(e: *Eyes, path: []const u8) AddError!page_region.Region {
        if (!allowed(path)) return error.Unreadable;
        const file = std.Io.Dir.cwd().openFile(e.io, path, .{}) catch return error.Unreadable;
        defer file.close(e.io);
        const stat = file.stat(e.io) catch return error.Unreadable;
        if (stat.kind != .file or stat.size == 0) return error.Unreadable;
        if (stat.size > vision.album.max_file) return error.TooLarge;
        var out = page_region.reserve(@intCast(stat.size)) catch return error.OutOfMemory;
        errdefer out.close();
        const n = file.readPositionalAll(e.io, out.bytes, 0) catch return error.Unreadable;
        if (n != out.bytes.len) return error.Unreadable;
        return out;
    }
    fn decodeText(data: []const u8) AddError!page_region.Region {
        const decoder = std.base64.standard.Decoder;
        const n = decoder.calcSizeForSlice(data) catch return error.Unreadable;
        if (n == 0) return error.Unreadable;
        if (n > vision.album.max_file) return error.TooLarge;
        var out = page_region.reserve(n) catch return error.OutOfMemory;
        errdefer out.close();
        decoder.decode(out.bytes[0..n], data) catch return error.Unreadable;
        return out;
    }
};

/// A file by its whole path. On Windows only one on a drive: a network path
/// would have it sign in to a server that a conversation names.
fn allowed(path: []const u8) bool {
    return if (builtin.os.tag == .windows) onDrive(path) else path.len > 1 and path[0] == '/';
}
fn onDrive(path: []const u8) bool {
    return path.len > 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/') and std.mem.findScalar(u8, path[2..], ':') == null;
}

test "only files on a drive are opened on Windows" {
    try std.testing.expect(onDrive("C:\\Users\\a.png") and onDrive("d:/a.png"));
    for ([_][]const u8{ "\\\\server\\share\\a.png", "//server/a.png", "a.png", "C:a.png", "\\\\?\\C:\\a.png", "C:\\a.png:stream", "/etc/passwd" }) |path| try std.testing.expect(!onDrive(path));
}

test "where words and pictures stand" {
    // Two words, 3 across and 2 down, a word, one left out, 2 across and 4
    // down, and words.
    const pictures = [_]Seen{
        .{ .size = .{ .width = 96, .height = 64 }, .at = 2 },
        .{ .size = .{ .width = 320, .height = 320 } },
        .{ .size = .{ .width = 64, .height = 128 }, .at = 9 },
    };
    const want = [_][3]i32{
        .{ 0, 0, 0 }, .{ 1, 1, 1 },
        .{ 2, 2, 2 }, .{ 2, 2, 3 },
        .{ 2, 2, 4 }, .{ 2, 3, 2 },
        .{ 2, 3, 3 }, .{ 2, 3, 4 },
        .{ 5, 5, 5 }, .{ 6, 6, 6 },
        .{ 6, 6, 7 }, .{ 6, 7, 6 },
        .{ 6, 7, 7 }, .{ 6, 8, 6 },
        .{ 6, 8, 7 }, .{ 6, 9, 6 },
        .{ 6, 9, 7 }, .{ 10, 10, 10 },
        .{ 11, 11, 11 },
    };
    for (want, 0..) |w, place| try std.testing.expectEqual(w, spotOf(&pictures, place));
    // A text alone stands as it always did.
    try std.testing.expectEqual([3]i32{ 77, 77, 77 }, spotOf(&.{}, 77));
}
