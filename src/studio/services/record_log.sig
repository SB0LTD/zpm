//! An append-only file of keyed records with an in-memory index of where the
//! newest version of each key is. The building block of `store.sig`.
//!
//! Damage handling: every record carries its own checked header, so a reader
//! that meets a bad record finds the next good one and goes on. A damaged
//! record costs that record (an older version of the same key, if one is
//! still in the file, becomes visible again) and is counted in `report`.
//! The random file id inside every header keeps record bytes that a user
//! pasted into a value from ever being mistaken for records of this file.
const std = @import("std");
const db_file = @import("db_file");
const sys = @import("sys.sig");

pub const Error = error{
    /// Another process has the store open.
    Busy,
    /// Written by a newer version of the program; nothing was touched.
    NewerFormat,
    /// The index has no room for another key.
    Full,
    TooLarge,
    BufferTooSmall,
    /// This record no longer matches its checksum.
    Damaged,
    DiskFailed,
    PathTooLong,
};

pub const header_len = 48;
const magic = "SBR1".*;
const format_version: u8 = 1;
pub const max_key: usize = 256;
pub const max_value: usize = 64 * 1024 * 1024;

const Header = struct {
    file_id: u64,
    seq: u64,
    time_ms: i64,
    value_len: u32,
    key_len: u16,
    kind: u8,
    deleted: bool,
    body_crc: u32,

    fn encode(h: Header, out: *[header_len]u8) void {
        @memset(out, 0);
        out[0..4].* = magic;
        std.mem.writeInt(u64, out[8..16], h.file_id, .little);
        std.mem.writeInt(u64, out[16..24], h.seq, .little);
        std.mem.writeInt(i64, out[24..32], h.time_ms, .little);
        std.mem.writeInt(u32, out[32..36], h.value_len, .little);
        std.mem.writeInt(u16, out[36..38], h.key_len, .little);
        out[38] = h.kind;
        out[39] = @intFromBool(h.deleted);
        std.mem.writeInt(u32, out[40..44], h.body_crc, .little);
        out[44] = format_version;
        std.mem.writeInt(u32, out[4..8], std.hash.Crc32.hash(out[8..]), .little);
    }

    fn decode(in: *const [header_len]u8) error{NewerFormat}!?Header {
        if (!std.mem.eql(u8, in[0..4], &magic)) return null;
        if (std.mem.readInt(u32, in[4..8], .little) != std.hash.Crc32.hash(in[8..])) return null;
        if (in[44] > format_version) return error.NewerFormat;
        const h: Header = .{
            .file_id = std.mem.readInt(u64, in[8..16], .little),
            .seq = std.mem.readInt(u64, in[16..24], .little),
            .time_ms = std.mem.readInt(i64, in[24..32], .little),
            .value_len = std.mem.readInt(u32, in[32..36], .little),
            .key_len = std.mem.readInt(u16, in[36..38], .little),
            .kind = in[38],
            .deleted = in[39] & 1 != 0,
            .body_crc = std.mem.readInt(u32, in[40..44], .little),
        };
        if (h.key_len == 0 or h.key_len > max_key or h.value_len > max_value) return null;
        return h;
    }

    fn total(h: Header) u64 {
        return header_len + @as(u64, h.key_len) + h.value_len;
    }
};

pub const Entry = struct {
    hash: u64,
    /// File offset of the record's header.
    offset: u64,
    time_ms: i64,
    body_crc: u32,
    value_len: u32,
    key_len: u16,
    kind: u8,
    live: bool,

    fn total(e: *const Entry) u64 {
        return header_len + @as(u64, e.key_len) + e.value_len;
    }
};

pub const Report = struct {
    records: u32 = 0,
    /// Stretches of the file that could not be read as records.
    damaged: u32 = 0,
    damaged_bytes: u64 = 0,
    /// Offset of the first one.
    first_damage: ?u64 = null,
    /// The last write was cut short by a crash and has been removed.
    torn_tail: bool = false,
};

/// `capacity` keys at once; a power of two.
pub fn Log(comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity) and capacity < 1 << 31);
    return struct {
        const Self = @This();
        const none: u32 = std.math.maxInt(u32);

        file: db_file.File = .{},
        path_buf: [sys.path_max]u8 = undefined,
        path_len: usize = 0,
        file_id: u64 = 0,
        seq: u64 = 0,
        end: u64 = 0,
        live_bytes: u64 = 0,
        is_open: bool = false,
        report: Report = .{},
        /// In order of first appearance; replaced values keep their place.
        entries: [capacity]Entry = undefined,
        len: usize = 0,
        live: usize = 0,
        table: [capacity * 2]u32 = undefined,
        buf: [64 * 1024]u8 = undefined,

        pub fn path(self: *const Self) []const u8 {
            return self.path_buf[0..self.path_len];
        }

        /// Open or create, check every record, and build the index.
        pub fn open(self: *Self, file_path: []const u8) Error!void {
            self.close();
            if (file_path.len + 32 > sys.path_max) return error.PathTooLong;
            @memcpy(self.path_buf[0..file_path.len], file_path);
            self.path_len = file_path.len;
            try self.finishCompaction();
            try self.openHandle();
            errdefer self.close();
            self.is_open = true;
            try self.scan();
        }

        fn openHandle(self: *Self) Error!void {
            var nb: sys.PathBuf = undefined;
            const n = sys.native(self.path(), &nb) catch return error.PathTooLong;
            self.file = db_file.File.open(n) catch |err| return if (err == error.DataDirectoryBusy) error.Busy else error.DiskFailed;
        }

        pub fn close(self: *Self) void {
            self.file.close();
            self.file = .{};
            self.is_open = false;
            self.len = 0;
            self.live = 0;
        }

        // ── Index ──

        fn resetIndex(self: *Self) void {
            self.len = 0;
            self.live = 0;
            self.live_bytes = 0;
            @memset(&self.table, none);
        }

        /// Keyed by the random file id, so colliding keys cannot be prepared;
        /// among a few thousand keys a 64-bit clash does not happen by chance.
        fn hashOf(self: *const Self, kind: u8, key: []const u8) u64 {
            return std.hash.XxHash64.hash(self.file_id ^ (@as(u64, kind) *% 0x9E3779B97F4A7C15), key);
        }

        fn slotOf(self: *const Self, hash: u64) struct { slot: usize, index: ?u32 } {
            var i: usize = @intCast(hash & (self.table.len - 1));
            while (true) : (i = (i + 1) & (self.table.len - 1)) {
                const at = self.table[i];
                if (at == none) return .{ .slot = i, .index = null };
                if (self.entries[at].hash == hash and self.entries[at].live) return .{ .slot = i, .index = at };
            }
        }

        /// Drop dead rows once the array is full.
        fn squeeze(self: *Self) void {
            var n: usize = 0;
            for (self.entries[0..self.len]) |e| if (e.live) {
                self.entries[n] = e;
                n += 1;
            };
            self.len = n;
            @memset(&self.table, none);
            for (self.entries[0..n], 0..) |*e, i| self.table[self.slotOf(e.hash).slot] = @intCast(i);
        }

        fn apply(self: *Self, h: Header, hash: u64, offset: u64) Error!void {
            const found = self.slotOf(hash);
            const entry: Entry = .{ .hash = hash, .offset = offset, .time_ms = h.time_ms, .body_crc = h.body_crc, .value_len = h.value_len, .key_len = h.key_len, .kind = h.kind, .live = true };
            if (found.index) |i| {
                self.live_bytes -= self.entries[i].total();
                if (h.deleted) {
                    self.entries[i].live = false;
                    self.live -= 1;
                    return;
                }
                self.entries[i] = entry;
            } else {
                if (h.deleted) return;
                var slot = found.slot;
                if (self.len == capacity) {
                    if (self.live == capacity) return error.Full;
                    self.squeeze();
                    slot = self.slotOf(hash).slot;
                }
                self.entries[self.len] = entry;
                self.table[slot] = @intCast(self.len);
                self.len += 1;
                self.live += 1;
            }
            self.live_bytes += h.total();
        }

        pub fn find(self: *const Self, kind: u8, key: []const u8) ?*const Entry {
            if (!self.is_open) return null;
            const i = self.slotOf(self.hashOf(kind, key)).index orelse return null;
            return &self.entries[i];
        }

        /// Room for one more new key?
        pub fn full(self: *const Self) bool {
            return self.live == capacity;
        }

        // ── Reading ──

        fn readAll(self: *Self, offset: u64, out: []u8) Error!void {
            var done: usize = 0;
            while (done < out.len) {
                const n = self.file.readAt(offset + done, out[done..]) catch return error.DiskFailed;
                if (n == 0) return error.Damaged;
                done += n;
            }
        }

        pub fn readKey(self: *Self, e: *const Entry, out: *[max_key]u8) Error![]const u8 {
            try self.readAll(e.offset + header_len, out[0..e.key_len]);
            return out[0..e.key_len];
        }

        /// The whole value, checked against its checksum again.
        pub fn read(self: *Self, e: *const Entry, out: []u8) Error![]u8 {
            if (e.value_len > out.len) return error.BufferTooSmall;
            var key: [max_key]u8 = undefined;
            var crc = std.hash.Crc32.init();
            crc.update(try self.readKey(e, &key));
            const value = out[0..e.value_len];
            try self.readAll(e.offset + header_len + e.key_len, value);
            crc.update(value);
            if (crc.final() != e.body_crc) return error.Damaged;
            return value;
        }

        /// Part of a value, unchecked; for reading long values in windows.
        pub fn readPart(self: *Self, e: *const Entry, at: u32, out: []u8) Error![]u8 {
            const n = @min(out.len, e.value_len -| at);
            try self.readAll(e.offset + header_len + e.key_len + at, out[0..n]);
            return out[0..n];
        }

        // ── Scan ──

        fn scan(self: *Self) Error!void {
            self.report = .{};
            self.resetIndex();
            self.file_id = 0;
            self.seq = 0;
            const size = self.file.length() catch return error.DiskFailed;
            var id_known = false;
            var pos: u64 = 0;
            while (pos < size) {
                var raw: [header_len]u8 = undefined;
                const left = size - pos;
                const h: ?Header = if (left < header_len) null else blk: {
                    try self.readAll(pos, &raw);
                    const h = try Header.decode(&raw) orelse break :blk null;
                    if ((id_known and h.file_id != self.file_id) or h.seq <= self.seq) break :blk null;
                    break :blk h;
                };
                if (h) |ok| {
                    if (ok.total() > left) {
                        // A whole header whose body was never finished.
                        try self.dropTail(pos);
                        return;
                    }
                    if (!id_known) {
                        id_known = true;
                        self.file_id = ok.file_id;
                    }
                    self.seq = ok.seq;
                    if (try self.checkBody(ok, pos)) |hash| {
                        try self.apply(ok, hash, pos);
                        self.report.records += 1;
                    } else self.damage(pos, ok.total());
                    pos += ok.total();
                    continue;
                }
                const next = try self.findHeader(pos + 1, size, id_known);
                if (next == size) {
                    if (left < header_len or try self.allZero(pos, size)) {
                        try self.dropTail(pos);
                        return;
                    }
                }
                self.damage(pos, next - pos);
                pos = next;
            }
            self.end = size;
            if (!id_known) self.file_id = sys.randomU64() | 1;
        }

        fn damage(self: *Self, at: u64, bytes: u64) void {
            self.report.damaged += 1;
            self.report.damaged_bytes += bytes;
            if (self.report.first_damage == null) self.report.first_damage = at;
        }

        fn dropTail(self: *Self, at: u64) Error!void {
            self.file.truncate(at) catch return error.DiskFailed;
            self.file.sync() catch return error.DiskFailed;
            self.end = at;
            self.report.torn_tail = true;
            if (self.file_id == 0) self.file_id = sys.randomU64() | 1;
        }

        /// The key's hash when the body matches its checksum.
        fn checkBody(self: *Self, h: Header, pos: u64) Error!?u64 {
            var crc = std.hash.Crc32.init();
            var left: u64 = h.total() - header_len;
            var at = pos + header_len;
            var hash: u64 = 0;
            while (left > 0) {
                const n: usize = @intCast(@min(left, self.buf.len));
                try self.readAll(at, self.buf[0..n]);
                // The key is at most 256 bytes, so it is in the first window.
                if (at == pos + header_len) hash = self.hashOf(h.kind, self.buf[0..h.key_len]);
                crc.update(self.buf[0..n]);
                at += n;
                left -= n;
            }
            return if (crc.final() == h.body_crc) hash else null;
        }

        /// Offset of the next believable header, or `size`.
        fn findHeader(self: *Self, from: u64, size: u64, id_known: bool) Error!u64 {
            var at = from;
            while (at + header_len <= size) {
                const n: usize = @intCast(@min(size - at, self.buf.len));
                try self.readAll(at, self.buf[0..n]);
                var i: usize = 0;
                while (i + header_len <= n) : (i += 1) {
                    if (self.buf[i] != magic[0]) continue;
                    const h = (Header.decode(self.buf[i..][0..header_len]) catch continue) orelse continue;
                    if (id_known and h.file_id != self.file_id) continue;
                    if (h.seq <= self.seq) continue;
                    return at + i;
                }
                if (at + n == size) break;
                at += n - header_len + 1;
            }
            return size;
        }

        fn allZero(self: *Self, from: u64, size: u64) Error!bool {
            var at = from;
            while (at < size) {
                const n: usize = @intCast(@min(size - at, self.buf.len));
                try self.readAll(at, self.buf[0..n]);
                if (!std.mem.allEqual(u8, self.buf[0..n], 0)) return false;
                at += n;
            }
            return true;
        }

        // ── Writing ──

        pub const Write = struct {
            kind: u8,
            key: []const u8,
            /// Joined without a separator.
            parts: []const []const u8 = &.{},
            delete: bool = false,
            /// Wait until the disk has it. Without this a crash may lose the
            /// newest records, never older ones.
            sync: bool = true,
            /// 0 = now.
            time_ms: i64 = 0,
        };

        pub fn append(self: *Self, w: Write) Error!void {
            if (!self.is_open) return error.DiskFailed;
            if (w.key.len == 0 or w.key.len > max_key) return error.TooLarge;
            var value_len: usize = 0;
            for (w.parts) |p| value_len += p.len;
            if (value_len > max_value) return error.TooLarge;
            const hash = self.hashOf(w.kind, w.key);
            if (!w.delete and self.full() and self.slotOf(hash).index == null) return error.Full;
            var crc = std.hash.Crc32.init();
            crc.update(w.key);
            for (w.parts) |p| crc.update(p);
            const h: Header = .{
                .file_id = self.file_id,
                .seq = self.seq + 1,
                .time_ms = if (w.time_ms == 0) sys.unixMs() else w.time_ms,
                .value_len = @intCast(value_len),
                .key_len = @intCast(w.key.len),
                .kind = w.kind,
                .deleted = w.delete,
                .body_crc = crc.final(),
            };
            self.writeRecord(&self.file, h, w.key, w.parts, w.sync) catch {
                try self.undoWrite();
                return error.DiskFailed;
            };
            self.seq = h.seq;
            const at = self.end;
            self.end += h.total();
            try self.apply(h, hash, at);
        }

        fn writeRecord(self: *Self, file: *db_file.File, h: Header, key: []const u8, parts: []const []const u8, do_sync: bool) db_file.Error!void {
            h.encode(self.buf[0..header_len]);
            @memcpy(self.buf[header_len..][0..key.len], key);
            var n = header_len + key.len;
            for (parts) |p| {
                if (p.len <= self.buf.len - n) {
                    @memcpy(self.buf[n..][0..p.len], p);
                    n += p.len;
                } else {
                    try file.appendAll(self.buf[0..n]);
                    n = 0;
                    try file.appendAll(p);
                }
            }
            if (n > 0) try file.appendAll(self.buf[0..n]);
            if (do_sync) try file.sync();
        }

        /// A failed write (disk full, device gone) may have left part of a
        /// record: cut the file back so later records follow a whole one.
        fn undoWrite(self: *Self) Error!void {
            self.file.close();
            self.file = .{};
            errdefer self.is_open = false;
            try self.openHandle();
            const size = self.file.length() catch return error.DiskFailed;
            if (size < self.end) return error.DiskFailed;
            self.file.truncate(self.end) catch return error.DiskFailed;
        }

        pub fn sync(self: *Self) Error!void {
            if (!self.is_open) return error.DiskFailed;
            self.file.sync() catch return error.DiskFailed;
        }

        // ── Compaction ──

        pub fn garbage(self: *const Self) u64 {
            return self.end - self.live_bytes;
        }

        /// Worth rewriting: more than 4 MB, and more than half, is dead. A
        /// file with damage is left alone until someone asks.
        pub fn wantsCompaction(self: *const Self) bool {
            return self.is_open and self.report.damaged == 0 and self.garbage() > 4 << 20 and self.garbage() > self.end / 2;
        }

        fn suffix(self: *const Self, out: []u8, comptime tail: []const u8) Error![]const u8 {
            return sys.suffixed(out, self.path(), tail) catch return error.PathTooLong;
        }

        /// Rewrite the file with only the current records. When damage was
        /// found the old file is kept beside it as "<name>.damaged-<time>".
        pub fn compact(self: *Self) Error!void {
            if (!self.is_open) return error.DiskFailed;
            var new_buf: [sys.path_max]u8 = undefined;
            const new_path = try self.suffix(&new_buf, ".compact");
            sys.removeFile(new_path) catch return error.DiskFailed;
            var nb: sys.PathBuf = undefined;
            {
                errdefer sys.removeFile(new_path) catch {};
                var out = db_file.File.createExclusive(sys.native(new_path, &nb) catch return error.PathTooLong) catch return error.DiskFailed;
                defer out.close();
                const id = sys.randomU64() | 1;
                var seq: u64 = 0;
                for (self.entries[0..self.len]) |*e| {
                    if (!e.live) continue;
                    seq += 1;
                    try self.copyRecord(&out, e, id, seq);
                }
                out.sync() catch return error.DiskFailed;
            }
            const keep = self.report.damaged > 0;
            const same = self.path_buf;
            const n = self.path_len;
            self.close();
            var nb2: sys.PathBuf = undefined;
            const from = sys.native(new_path, &nb) catch return error.PathTooLong;
            if (keep) {
                var old_buf: [sys.path_max]u8 = undefined;
                const old = std.fmt.bufPrint(&old_buf, "{s}.damaged-{d}", .{ same[0..n], sys.unixMs() }) catch return error.PathTooLong;
                var nb3: sys.PathBuf = undefined;
                db_file.publishNew(sys.native(same[0..n], &nb2) catch return error.PathTooLong, sys.native(old, &nb3) catch return error.PathTooLong) catch return error.DiskFailed;
            }
            db_file.replaceAtomic(from, sys.native(same[0..n], &nb2) catch return error.PathTooLong) catch return error.DiskFailed;
            try self.open(same[0..n]);
        }

        fn copyRecord(self: *Self, out: *db_file.File, e: *const Entry, id: u64, seq: u64) Error!void {
            const h: Header = .{ .file_id = id, .seq = seq, .time_ms = e.time_ms, .value_len = e.value_len, .key_len = e.key_len, .kind = e.kind, .deleted = false, .body_crc = e.body_crc };
            var raw: [header_len]u8 = undefined;
            h.encode(&raw);
            out.appendAll(&raw) catch return error.DiskFailed;
            var crc = std.hash.Crc32.init();
            var at = e.offset + header_len;
            var left: u64 = e.total() - header_len;
            while (left > 0) {
                const n: usize = @intCast(@min(left, self.buf.len));
                try self.readAll(at, self.buf[0..n]);
                crc.update(self.buf[0..n]);
                out.appendAll(self.buf[0..n]) catch return error.DiskFailed;
                at += n;
                left -= n;
            }
            if (crc.final() != e.body_crc) return error.Damaged;
        }

        /// After a crash inside `compact`: the rewritten file counts only once
        /// the old one is out of the way, which happens after it is complete.
        fn finishCompaction(self: *Self) Error!void {
            var new_buf: [sys.path_max]u8 = undefined;
            const new_path = try self.suffix(&new_buf, ".compact");
            if (!sys.exists(new_path)) return;
            if (sys.exists(self.path())) {
                sys.removeFile(new_path) catch return error.DiskFailed;
                return;
            }
            var a: sys.PathBuf = undefined;
            var b: sys.PathBuf = undefined;
            db_file.publishNew(sys.native(new_path, &a) catch return error.PathTooLong, sys.native(self.path(), &b) catch return error.PathTooLong) catch return error.DiskFailed;
        }
    };
}
