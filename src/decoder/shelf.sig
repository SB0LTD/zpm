//! What a model has read, kept in a folder: a conversation that comes back,
//! also after the engine was closed, need not be read again. One file for
//! each, with its tokens in the clear, the oldest deleted when there are too
//! many. Nothing that goes wrong here stops an answer.
//!
//! A model whose layers carry states is kept as it stood at its latest copy of
//! them (Decoder.mark), and only all of a file can be used.
const std = @import("std");
const exported = @import("model_export");
const Decoder = @import("decoder.sig").Decoder;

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

pub const Found = struct { name: [40]u8, name_len: usize, common: usize, len: usize };

pub const Shelf = struct {
    folder: []const u8,
    /// Bytes of all files together.
    limit: u64,
    io: std.Io,
    /// Only files all of whose tokens are the beginning of a text help.
    whole: bool = false,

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

    const Seen = struct { head: Head, common: usize, size: u64, time: i96 };
    /// How much of `tokens` a file begins with.
    fn look(s: *const Shelf, dir: std.Io.Dir, name: []const u8, print: u64, tokens: []const u32) !Seen {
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
        return out;
    }
    fn ours(entry: std.Io.Dir.Entry) bool {
        return entry.name.len <= 40 and std.mem.endsWith(u8, entry.name, ending);
    }

    /// The file that begins most like `tokens`.
    pub fn find(s: *const Shelf, print: u64, tokens: []const u32) ?Found {
        const dir = s.open() orelse return null;
        defer dir.close(s.io);
        var best: ?Found = null;
        var it = dir.iterate();
        while (it.next(s.io) catch null) |entry| if (ours(entry)) {
            const seen = s.look(dir, entry.name, print, tokens) catch continue;
            if (seen.common < @max(least, 1 + if (best) |b| b.common else 0)) continue;
            if (s.whole and seen.common != seen.head.len) continue;
            best = .{ .name = undefined, .name_len = entry.name.len, .common = seen.common, .len = @intCast(seen.head.len) };
            @memcpy(best.?.name[0..entry.name.len], entry.name);
        };
        return best;
    }
    /// Numbers of a layer's index that so many places complete.
    fn poolNumbers(d: *const Decoder, len: usize) usize {
        return d.m.index.poolsOf(len) * d.m.index.size;
    }
    /// Puts the first `f.common` places into `slot`.
    pub fn load(s: *const Shelf, d: *Decoder, slot: usize, f: *const Found) !void {
        const dir = s.open() orelse return error.FileNotFound;
        defer dir.close(s.io);
        const name = f.name[0..f.name_len];
        const file = try dir.openFile(s.io, name, .{});
        defer file.close(s.io);
        var at: u64 = @sizeOf(Head) + 4 * f.len;
        const stateful = d.m.stateful();
        if (stateful) {
            if (f.common != f.len or f.len < 2) return error.Damaged;
            // What a table of word pairs asks for next begins with the last
            // two tokens.
            var two: [2]u32 = undefined;
            if (try file.readPositionalAll(s.io, std.mem.asBytes(&two), at - 8) != 8) return error.Damaged;
            d.markAt(slot, f.len, .{ two[1], two[0] });
        }
        errdefer d.forget(slot);
        for (0..d.m.layers.len) |layer| {
            if (d.m.stateSize(layer) > 0) {
                const to = std.mem.sliceAsBytes(d.markedState(slot, layer));
                if (try file.readPositionalAll(s.io, to, at) != to.len) return error.Damaged;
                at += to.len;
            }
            if (stateful and d.m.carries(layer)) continue;
            const pools = poolNumbers(d, f.len);
            var from: usize = 0;
            while (from < pools) {
                const now = std.mem.bytesAsSlice(f32, room[0..])[0..@min(room.len / 4, pools - from)];
                const bytes = std.mem.sliceAsBytes(now);
                if (try file.readPositionalAll(s.io, bytes, at) != bytes.len) return error.Damaged;
                try d.putPools(layer, slot, from, now);
                from += now.len;
                at += bytes.len;
            }
            for (0..2 * d.m.groups) |group| for (d.shape.parts(f.len), d.shape.parts(f.common)) |whole, part| {
                var done: usize = 0;
                while (done < part.len) {
                    const now = room[0..@min(room.len, part.len - done)];
                    if (try file.readPositionalAll(s.io, now, at + done) != now.len) return error.Damaged;
                    try d.put(layer, slot, group, part.at + done, now);
                    done += now.len;
                }
                at += whole.len;
            };
        }
        if (stateful and d.goBack(slot, f.len) != f.len) return error.Damaged;
        // Written again, its beginning makes it the one used last.
        const again = dir.openFile(s.io, name, .{ .mode = .read_write }) catch return;
        defer again.close(s.io);
        again.writePositionalAll(s.io, "sigkept1", 0) catch {};
    }

    /// Keeps what stands in `slot`. A file that it goes on from is deleted.
    pub fn save(s: *const Shelf, d: *Decoder, slot: usize, print: u64, read: []const u32) !void {
        const stateful = d.m.stateful();
        const tokens = read[0..if (stateful) @min(d.marked(slot), read.len) else read.len];
        if (tokens.len < least or (stateful and tokens.len != d.marked(slot))) return;
        var bytes: u64 = @sizeOf(Head) + 4 * tokens.len;
        const carrying = if (stateful) d.m.countOf(0, d.m.layers.len, true) else 0;
        for (d.shape.parts(tokens.len)) |part| bytes += part.len * 2 * d.m.groups * (d.m.layers.len - carrying);
        if (stateful) bytes += 4 * (d.m.statesOf(0, d.m.layers.len) + poolNumbers(d, tokens.len) * (d.m.layers.len - carrying));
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
                const seen = s.look(dir, entry.name, print, tokens) catch Seen{ .head = undefined, .common = 0, .size = 0, .time = first };
                // All of it is there already.
                if (seen.common == tokens.len) return;
                sum += seen.size;
                const time = if (seen.common > 0 and seen.common == seen.head.len) first else seen.time;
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
            for (0..d.m.layers.len) |layer| {
                if (d.m.stateSize(layer) > 0) try out.put(std.mem.sliceAsBytes(d.markedState(slot, layer)));
                if (stateful and d.m.carries(layer)) continue;
                const pools = poolNumbers(d, tokens.len);
                if (pools > 0) try out.flush();
                var from: usize = 0;
                while (from < pools) {
                    const now = std.mem.bytesAsSlice(f32, room[0..])[0..@min(room.len / 4, pools - from)];
                    try d.takePools(layer, slot, from, now);
                    out.used = 4 * now.len;
                    try out.flush();
                    from += now.len;
                }
                for (0..2 * d.m.groups) |group| for (d.shape.parts(tokens.len)) |part| {
                    var done: usize = 0;
                    while (done < part.len) {
                        if (out.used == room.len) try out.flush();
                        const now = room[out.used..][0..@min(room.len - out.used, part.len - done)];
                        try d.take(layer, slot, group, part.at + done, now);
                        out.used += now.len;
                        done += now.len;
                    }
                };
            }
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
