//! What a model has read, kept in a folder: a conversation that comes back,
//! also after the engine was closed, need not be read again. One file for
//! each, with its tokens in the clear, the oldest deleted when there are too
//! many. Nothing that goes wrong here stops an answer.
const std = @import("std");
const exported = @import("model_export");
const decoder = @import("decoder.sig");
const Decoder = decoder.Decoder;

/// Shorter ones are read again as fast.
pub const least = 128;
const ending = ".kept";

const Head = extern struct {
    magic: [8]u8 = "sigkept1".*,
    /// Model, form of the memory and adapters: only the same can use it.
    print: u64,
    len: u64,
    bytes: u64,
};

/// `reached`: how far the conversation had been read once, which tells what
/// the layers that keep only a window still have. It stands behind the tokens
/// in the files of models with such layers.
pub const Found = struct { name: [40]u8, name_len: usize, common: usize, len: usize, reached: usize };

pub const Shelf = struct {
    folder: []const u8,
    /// Bytes of all files together.
    limit: u64,
    io: std.Io,

    var room: [4 << 20]u8 align(8) = undefined;

    fn open(s: *const Shelf) ?std.Io.Dir {
        return std.Io.Dir.cwd().openDir(s.io, s.folder, .{ .iterate = true }) catch null;
    }
    /// Makes sure of the folder. False: it can not be used.
    pub fn ready(s: *const Shelf) bool {
        std.Io.Dir.cwd().createDirPath(s.io, s.folder) catch return false;
        const dir = s.open() orelse return false;
        dir.close(s.io);
        return true;
    }

    const Seen = struct { head: Head, common: usize, size: u64, time: i96, reached: u64 = 0 };
    /// How much of `tokens` a file begins with.
    fn look(s: *const Shelf, dir: std.Io.Dir, name: []const u8, print: u64, tokens: []const u32, ring: bool) !Seen {
        const file = try dir.openFile(s.io, name, .{});
        defer file.close(s.io);
        const stat = try file.stat(s.io);
        var out: Seen = .{ .head = undefined, .common = 0, .size = stat.size, .time = stat.mtime.nanoseconds };
        const head = std.mem.asBytes(&out.head);
        if (try file.readPositionalAll(s.io, head, 0) != head.len) return error.Damaged;
        if (!std.mem.eql(u8, &out.head.magic, "sigkept1") or out.head.bytes != stat.size or out.head.len > stat.size / 4) return error.Damaged;
        if (out.head.print != print) return out;
        const most: usize = @intCast(@min(out.head.len, tokens.len));
        while (out.common < most) {
            const want = @min(room.len / 4, most - out.common);
            const got = room[0 .. want * 4];
            if (try file.readPositionalAll(s.io, got, head.len + 4 * out.common) != got.len) return error.Damaged;
            const bytes = std.mem.sliceAsBytes(tokens[out.common..][0..want]);
            const same = (std.mem.findDiff(u8, bytes, got) orelse bytes.len) / 4;
            out.common += same;
            if (same < want) break;
        }
        out.reached = out.head.len;
        if (ring and try file.readPositionalAll(s.io, std.mem.asBytes(&out.reached), head.len + 4 * out.head.len) != 8) return error.Damaged;
        return out;
    }
    fn ours(entry: std.Io.Dir.Entry) bool {
        return entry.name.len <= 40 and std.mem.endsWith(u8, entry.name, ending);
    }

    /// The first place that a layer still has.
    fn firstOf(d: *const Decoder, layer: usize, reached: usize) usize {
        const places = d.shape(layer).places;
        return if (places < d.plan.context) reached -| places else 0;
    }

    /// The file that begins most like `tokens`, of those that `d` can go on
    /// from.
    pub fn find(s: *const Shelf, d: *const Decoder, print: u64, tokens: []const u32) ?Found {
        const dir = s.open() orelse return null;
        defer dir.close(s.io);
        const ring = decoder.ringOf(d.m, d.plan) != null;
        var best: ?Found = null;
        var it = dir.iterate();
        while (it.next(s.io) catch null) |entry| if (ours(entry)) {
            const seen = s.look(dir, entry.name, print, tokens, ring) catch continue;
            if (seen.common < @max(least, 1 + if (best) |b| b.common else 0)) continue;
            const reached = std.math.cast(usize, seen.reached) orelse continue;
            if (!d.goesBack(reached, seen.common)) continue;
            best = .{ .name = undefined, .name_len = entry.name.len, .common = seen.common, .len = @intCast(seen.head.len), .reached = reached };
            @memcpy(best.?.name[0..entry.name.len], entry.name);
        };
        return best;
    }
    /// Puts the first `f.common` places into `slot`.
    pub fn load(s: *const Shelf, d: *Decoder, slot: usize, f: *const Found) !void {
        const dir = s.open() orelse return error.FileNotFound;
        defer dir.close(s.io);
        const name = f.name[0..f.name_len];
        const file = try dir.openFile(s.io, name, .{});
        defer file.close(s.io);
        var at: u64 = @sizeOf(Head) + 4 * f.len + if (decoder.ringOf(d.m, d.plan) != null) @as(u64, 8) else 0;
        d.reached[slot] = f.reached;
        for (0..d.m.layers.len) |layer| {
            const shape = d.shape(layer);
            const first = firstOf(d, layer, f.reached);
            const all = shape.runs(first, f.len);
            for (0..2 * d.m.groups) |group| for ([_]usize{ 0, 2 }) |i| {
                // In the file the places follow each other.
                var from = at;
                for (shape.runs(first, f.common)[i..][0..2]) |part| {
                    var done: usize = 0;
                    while (done < part.len) {
                        const now = room[0..@min(room.len, part.len - done)];
                        if (try file.readPositionalAll(s.io, now, from + done) != now.len) return error.Damaged;
                        try d.put(layer, slot, group, part.at + done, now);
                        done += now.len;
                    }
                    from += part.len;
                }
                at += all[i].len + all[i + 1].len;
            };
        }
        // Written again, its beginning makes it the one used last.
        const again = dir.openFile(s.io, name, .{ .mode = .read_write }) catch return;
        defer again.close(s.io);
        again.writePositionalAll(s.io, "sigkept1", 0) catch {};
    }

    /// Keeps what stands in `slot`. A file that it goes on from is deleted,
    /// unless only that one could go back so far.
    pub fn save(s: *const Shelf, d: *Decoder, slot: usize, print: u64, tokens: []const u32) !void {
        if (tokens.len < least) return;
        const ring = decoder.ringOf(d.m, d.plan) != null;
        const reached: u64 = @max(d.reached[slot], tokens.len);
        if (!d.goesBack(@intCast(reached), tokens.len)) return;
        var bytes: u64 = @sizeOf(Head) + 4 * tokens.len + if (ring) @as(u64, 8) else 0;
        for (0..d.m.layers.len) |layer| for (d.shape(layer).runs(firstOf(d, layer, @intCast(reached)), tokens.len)) |part| {
            bytes += part.len * 2 * d.m.groups;
        };
        if (bytes > s.limit) return;
        const dir = s.open() orelse return error.FileNotFound;
        defer dir.close(s.io);
        while (true) {
            var sum: u64 = bytes;
            // Those that this one goes on from count as older than all.
            const first = std.math.minInt(i96);
            var oldest: i96 = std.math.maxInt(i96);
            var name: [40]u8 = undefined;
            var len: usize = 0;
            var it = dir.iterate();
            while (try it.next(s.io)) |entry| if (ours(entry)) {
                const seen = s.look(dir, entry.name, print, tokens, ring) catch Seen{ .head = undefined, .common = 0, .size = 0, .time = first };
                // All of it is there already.
                if (seen.common == tokens.len) return;
                sum += seen.size;
                const time = if (!ring and seen.common > 0 and seen.common == seen.head.len) first else seen.time;
                if (time < oldest) {
                    oldest = time;
                    @memcpy(name[0..entry.name.len], entry.name);
                    len = entry.name.len;
                }
            };
            if (len == 0 or (sum <= s.limit and oldest != first)) break;
            try dir.deleteFile(s.io, name[0..len]);
        }
        // Never the last of the disk.
        if (exported.disk.freeSpace(s.folder)) |free| if (free < bytes + (2 << 30)) return error.NoSpaceLeft;

        const unfinished = "writing.part";
        errdefer dir.deleteFile(s.io, unfinished) catch {};
        {
            const file = try dir.createFile(s.io, unfinished, .{});
            defer file.close(s.io);
            var out: Out = .{ .s = s, .file = file };
            try out.put(std.mem.asBytes(&Head{ .print = print, .len = tokens.len, .bytes = bytes }));
            try out.put(std.mem.sliceAsBytes(tokens));
            if (ring) try out.put(std.mem.asBytes(&reached));
            for (0..d.m.layers.len) |layer| for (0..2 * d.m.groups) |group| for (d.shape(layer).runs(firstOf(d, layer, @intCast(reached)), tokens.len)) |part| {
                var done: usize = 0;
                while (done < part.len) {
                    if (out.used == room.len) try out.flush();
                    const now = room[out.used..][0..@min(room.len - out.used, part.len - done)];
                    try d.take(layer, slot, group, part.at + done, now);
                    out.used += now.len;
                    done += now.len;
                }
            };
            try out.flush();
        }
        var name: [40]u8 = undefined;
        const full = std.fmt.bufPrint(&name, "{x:0>16}" ++ ending, .{std.hash.Wyhash.hash(print, std.mem.sliceAsBytes(tokens))}) catch unreachable;
        try dir.rename(unfinished, dir, full, s.io);
    }
    const Out = struct {
        s: *const Shelf,
        file: std.Io.File,
        at: u64 = 0,
        used: usize = 0,

        fn put(o: *Out, bytes: []const u8) !void {
            var rest = bytes;
            while (rest.len > 0) {
                if (o.used == room.len) try o.flush();
                const now = @min(rest.len, room.len - o.used);
                @memcpy(room[o.used..][0..now], rest[0..now]);
                o.used += now;
                rest = rest[now..];
            }
        }
        fn flush(o: *Out) !void {
            try o.file.writePositionalAll(o.s.io, room[0..o.used], o.at);
            o.at += o.used;
            o.used = 0;
        }
    };
};
