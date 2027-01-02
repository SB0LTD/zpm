//! Durable storage for the studio: settings, model settings, downloads, API
//! keys, chats and their messages.
//!
//! Why append logs and not the embedded SQL engine: the SQL engine's
//! capacities are fixed at compile time and held in memory, which suits a
//! server but not one long chat among thousands of short ones; and its log
//! and snapshot guard the database as a whole, while the requirement here is
//! that a damaged record costs only itself. One small log for everything the
//! lists need, plus one log per chat, gives that directly: writing a message
//! is one append, opening the program reads no messages, and damage stays
//! inside one chat.
//!
//! Layout below the store folder:
//!   main.log           settings, chat headers, downloads, keys
//!   chats/<id>.log     messages of one chat and a copy of its header
//!   chats/<id>.deleted a deletion that a crash interrupted; finished on open
//!
//! Secrets do not belong here: see secrets.sig.
const std = @import("std");
const json = @import("json_pull");
const worker = @import("worker_thread");
const sys = @import("sys.sig");
const text = @import("text.sig");
const record_log = @import("record_log.sig");
const Cancel = @import("net_socket.sig").Cancel;

pub const Error = record_log.Error || error{ NotFound, TextFull, RowsFull, Cancelled, NotOpen };

/// Stored in files: never renumber.
pub const Kind = enum(u8) {
    setting = 1,
    chat = 2,
    model_settings = 3,
    download = 4,
    api_key = 5,
    preset = 6,
    project = 7,
    message = 16,
    _,
};

pub const Role = enum(u8) { system = 0, user = 1, assistant = 2, tool = 3, _ };

pub const Chat = struct {
    id: u64,
    title: []const u8 = "",
    /// Model used last.
    model: []const u8 = "",
    project: []const u8 = "",
    section: []const u8 = "",
    created_ms: i64 = 0,
    /// Last change of any kind; lists sort by it.
    updated_ms: i64 = 0,
    messages: u32 = 0,
    pinned: bool = false,
    archived: bool = false,
    unread: bool = false,
    favourite: bool = false,
    /// Chat this one was forked from, 0 for none.
    forked_from: u64 = 0,
    /// Free for the caller: one JSON value, or empty.
    extra: []const u8 = "",
};

pub const Message = struct {
    /// 0 when appending: the store numbers messages 1, 2, 3 ... in a chat.
    id: u64 = 0,
    /// The message this one answers, 0 for the first: regenerated answers
    /// share a parent.
    parent: u64 = 0,
    role: Role,
    created_ms: i64 = 0,
    model: []const u8 = "",
    /// Free for the caller: attachments, reasoning, timings as JSON.
    meta: []const u8 = "",
    content: []const u8 = "",
};

pub const Config = struct {
    /// Settings, chats, downloads and so on, together.
    entries: usize = 16 * 1024,
    /// Messages in one chat.
    messages: usize = 16 * 1024,
};

pub const Report = struct {
    main: record_log.Report = .{},
    /// Chats whose header was lost and has been rebuilt from their own file.
    recovered_chats: u32 = 0,
    /// Chat files that could not be opened at all.
    unreadable_chats: u32 = 0,
    finished_deletions: u32 = 0,
};

pub const ChatFilter = struct {
    /// Words the title must contain, any case; empty for all.
    title: []const u8 = "",
    project: ?[]const u8 = null,
    archived: ?bool = false,
    order: enum { updated, created } = .updated,
    pinned_first: bool = true,
};

pub const Hit = struct {
    chat: u64,
    message: u64,
    /// Byte offset of the match in the message's content.
    offset: u32,
    /// Who wrote the message.
    role: Role = .user,
    snippet_buf: [160]u8 = undefined,
    snippet_len: u8 = 0,

    pub fn snippet(self: *const Hit) []const u8 {
        return self.snippet_buf[0..self.snippet_len];
    }
};

/// Where a message search goes on. Chats changed meanwhile may be seen twice
/// or be missed; start again for an exact result.
pub const SearchCursor = struct {
    chat: usize = 0,
    message: usize = 0,
    /// Chats there were when the search began.
    total: usize = 0,
    begun: bool = false,
    done: bool = false,
    /// Chats that could not be read.
    skipped: u32 = 0,
};

const chat_value_max = 16 * 1024;
const message_head = 24;

/// Safe to use from several threads. A few MB with the default capacities:
/// keep it in static or caller-owned storage.
pub fn Store(comptime config: Config) type {
    return struct {
        const Self = @This();
        const MainLog = record_log.Log(config.entries);
        const ChatLog = record_log.Log(config.messages);
        const Order = struct { key: i64, id: u64, pinned: bool };

        mutex: worker.Mutex = .{},
        opened: bool = false,
        dir_buf: [sys.path_max]u8 = undefined,
        dir_len: usize = 0,
        main: MainLog = .{},
        /// The chat being read or written.
        chat: ChatLog = .{},
        chat_id: u64 = 0,
        next_message: u64 = 1,
        /// Latest change time handed out; times never repeat, so lists have
        /// one order however fast changes come.
        last_change: i64 = 0,
        /// Used by search, so the current chat keeps its place.
        other: ChatLog = .{},
        order: [config.entries]Order = undefined,
        /// Chats in the order a search goes through them.
        search_order: [config.entries]u64 = undefined,
        scratch: [chat_value_max]u8 = undefined,
        window: [64 * 1024]u8 = undefined,
        report: Report = .{},

        // ── Open and close ──

        pub fn open(self: *Self, dir: []const u8) Error!Report {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.closeLocked();
            if (dir.len + 64 > sys.path_max) return error.PathTooLong;
            @memcpy(self.dir_buf[0..dir.len], dir);
            self.dir_len = dir.len;
            var buf: [sys.path_max]u8 = undefined;
            sys.makeDirs(try self.within(&buf, "chats")) catch return error.DiskFailed;
            try self.main.open(try self.within(&buf, "main.log"));
            errdefer self.closeLocked();
            self.opened = true;
            self.report = .{ .main = self.main.report };
            try self.reconcile();
            if (self.main.wantsCompaction()) try self.main.compact();
            return self.report;
        }

        pub fn close(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.closeLocked();
        }

        fn closeLocked(self: *Self) void {
            self.main.close();
            self.chat.close();
            self.other.close();
            self.chat_id = 0;
            self.opened = false;
        }

        fn within(self: *const Self, out: []u8, name: []const u8) Error![]const u8 {
            return sys.join(out, self.dir_buf[0..self.dir_len], name) catch error.PathTooLong;
        }

        fn chatPath(self: *const Self, out: []u8, id: u64, comptime ending: []const u8) Error![]const u8 {
            var name: [40]u8 = undefined;
            return self.within(out, std.fmt.bufPrint(&name, sys.local("chats\\{x:0>16}") ++ ending, .{id}) catch unreachable);
        }

        /// Finish interrupted deletions and rebuild lost chat headers.
        fn reconcile(self: *Self) Error!void {
            var buf: [sys.path_max]u8 = undefined;
            var dir: sys.Dir = .{};
            dir.open(try self.within(&buf, "chats")) catch return error.DiskFailed;
            defer dir.close();
            while (dir.next() catch return error.DiskFailed) |e| {
                if (e.directory or e.name.len < 17 or e.name[16] != '.') continue;
                const id = std.fmt.parseInt(u64, e.name[0..16], 16) catch continue;
                const ending = e.name[16..];
                if (std.mem.eql(u8, ending, ".deleted")) {
                    try self.finishDelete(id);
                    self.report.finished_deletions += 1;
                } else if (std.mem.eql(u8, ending, ".log") and self.main.find(@backingInt(Kind.chat), &chatKey(id)) == null) {
                    self.recoverChat(id) catch |err| switch (err) {
                        error.Full => return err,
                        else => self.report.unreadable_chats += 1,
                    };
                }
            }
        }

        fn recoverChat(self: *Self, id: u64) Error!void {
            try self.useChat(id);
            var chat: Chat = .{ .id = id };
            var copy: [chat_value_max]u8 = undefined;
            var arena_buf: [chat_value_max]u8 = undefined;
            var arena: text.Arena = .{ .buf = &arena_buf };
            if (self.chat.find(@backingInt(Kind.chat), "header")) |e| {
                if (self.chat.read(e, &copy)) |value| {
                    chat = decodeChat(id, value, &arena) orelse chat;
                } else |_| {}
            }
            for (self.chat.entries[0..self.chat.len]) |e| if (e.live and e.kind == @backingInt(Kind.message)) {
                if (chat.created_ms == 0) chat.created_ms = e.time_ms;
                chat.updated_ms = @max(chat.updated_ms, e.time_ms);
            };
            chat.messages = self.messageCount();
            // An empty file with nothing to show is a chat that was never
            // finished being created.
            if (chat.messages == 0 and chat.title.len == 0) return self.removeChatFiles(id);
            try self.writeChat(chat, true);
            self.report.recovered_chats += 1;
        }

        // ── Plain records ──

        pub fn put(self: *Self, kind: Kind, key: []const u8, value: []const u8) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.putLocked(kind, key, value, true);
        }

        /// Without waiting for the disk: for values that change often.
        pub fn putLazy(self: *Self, kind: Kind, key: []const u8, value: []const u8) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.putLocked(kind, key, value, false);
        }

        fn putLocked(self: *Self, kind: Kind, key: []const u8, value: []const u8, wait: bool) Error!void {
            if (!self.opened) return error.NotOpen;
            try self.main.append(.{ .kind = @backingInt(kind), .key = key, .parts = &.{value}, .sync = wait });
            if (self.main.wantsCompaction()) try self.main.compact();
        }

        /// The value, in `out`; null when the key is not there.
        pub fn get(self: *Self, kind: Kind, key: []const u8, out: []u8) Error!?[]u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            const e = self.main.find(@backingInt(kind), key) orelse return null;
            return try self.main.read(e, out);
        }

        /// Deleting something that is not there is fine.
        pub fn delete(self: *Self, kind: Kind, key: []const u8) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            if (self.main.find(@backingInt(kind), key) == null) return;
            try self.main.append(.{ .kind = @backingInt(kind), .key = key, .delete = true });
        }

        pub fn flush(self: *Self) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            try self.main.sync();
            if (self.chat.is_open) try self.chat.sync();
        }

        /// Keys of one kind, one per call, oldest first. Start with `at` = 0;
        /// null at the end. Do not delete while walking.
        pub fn nextKey(self: *Self, kind: Kind, at: *usize, out: *[record_log.max_key]u8) Error!?[]const u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            while (at.* < self.main.len) {
                const e = &self.main.entries[at.*];
                at.* += 1;
                if (e.live and e.kind == @backingInt(kind)) return try self.main.readKey(e, out);
            }
            return null;
        }

        // ── Chats ──

        fn chatKey(id: u64) [16]u8 {
            var key: [16]u8 = undefined;
            _ = std.fmt.bufPrint(&key, "{x:0>16}", .{id}) catch unreachable;
            return key;
        }

        /// Make a chat; `chat.id` is ignored and the new id returned.
        pub fn createChat(self: *Self, chat: Chat) Error!u64 {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            return self.createLocked(chat);
        }

        fn createLocked(self: *Self, chat: Chat) Error!u64 {
            if (self.main.full()) return error.Full;
            var c = chat;
            // Random ids never collide with a chat deleted earlier or
            // imported from another machine.
            c.id = sys.randomU64() | 1;
            const now = sys.unixMs();
            if (c.created_ms == 0) c.created_ms = now;
            if (c.updated_ms == 0) c.updated_ms = self.changeTime();
            c.messages = 0;
            try self.useChat(c.id);
            errdefer self.removeChatFiles(c.id) catch {};
            try self.writeChat(c, true);
            return c.id;
        }

        pub fn getChat(self: *Self, id: u64, arena: *text.Arena) Error!Chat {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            return self.readChat(id, arena);
        }

        fn readChat(self: *Self, id: u64, arena: *text.Arena) Error!Chat {
            const e = self.main.find(@backingInt(Kind.chat), &chatKey(id)) orelse return error.NotFound;
            const value = try self.main.read(e, &self.scratch);
            const before = arena.len;
            return decodeChat(id, value, arena) orelse {
                // Only a full arena makes a value we wrote undecodable.
                arena.len = before;
                return error.TextFull;
            };
        }

        /// Replace a chat's header (title, pin, project ...). The message
        /// count is the store's own and stays right whatever is passed.
        pub fn updateChat(self: *Self, chat: Chat) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            var arena_buf: [chat_value_max]u8 = undefined;
            var arena: text.Arena = .{ .buf = &arena_buf };
            const old = try self.readChat(chat.id, &arena);
            var c = chat;
            c.messages = old.messages;
            try self.useChat(chat.id);
            try self.writeChat(c, true);
        }

        /// The header goes to the main log, and to the chat's own file so the
        /// chat can be listed again should the main log lose it.
        fn writeChat(self: *Self, chat: Chat, own_copy: bool) Error!void {
            var out: [chat_value_max]u8 = undefined;
            const value = encodeChat(chat, &out) orelse return error.TooLarge;
            if (own_copy) try self.chat.append(.{ .kind = @backingInt(Kind.chat), .key = "header", .parts = &.{value} });
            try self.putLocked(.chat, &chatKey(chat.id), value, own_copy);
        }

        pub fn deleteChat(self: *Self, id: u64) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            if (self.main.find(@backingInt(Kind.chat), &chatKey(id)) == null) return error.NotFound;
            // First the rename: from here on a crash finishes the deletion
            // instead of bringing the chat back.
            if (self.chat_id == id) self.releaseChat();
            var a: [sys.path_max]u8 = undefined;
            var b: [sys.path_max]u8 = undefined;
            const from = try self.chatPath(&a, id, ".log");
            const to = try self.chatPath(&b, id, ".deleted");
            if (sys.exists(from)) {
                var na: sys.PathBuf = undefined;
                var nb: sys.PathBuf = undefined;
                @import("db_file").replaceAtomic(sys.native(from, &na) catch return error.PathTooLong, sys.native(to, &nb) catch return error.PathTooLong) catch return error.DiskFailed;
            }
            try self.finishDelete(id);
        }

        fn finishDelete(self: *Self, id: u64) Error!void {
            if (self.main.find(@backingInt(Kind.chat), &chatKey(id)) != null) {
                try self.main.append(.{ .kind = @backingInt(Kind.chat), .key = &chatKey(id), .delete = true });
            }
            try self.removeChatFiles(id);
        }

        fn removeChatFiles(self: *Self, id: u64) Error!void {
            if (self.chat_id == id) self.releaseChat();
            var buf: [sys.path_max]u8 = undefined;
            sys.removeFile(try self.chatPath(&buf, id, ".log")) catch return error.DiskFailed;
            sys.removeFile(try self.chatPath(&buf, id, ".deleted")) catch return error.DiskFailed;
        }

        /// Number of chats that pass the filter; fills `self.order`.
        fn arrange(self: *Self, filter: ChatFilter) Error!usize {
            var n: usize = 0;
            for (self.main.entries[0..self.main.len]) |*e| {
                if (!e.live or e.kind != @backingInt(Kind.chat)) continue;
                var key: [record_log.max_key]u8 = undefined;
                const id = std.fmt.parseInt(u64, self.main.readKey(e, &key) catch continue, 16) catch continue;
                var arena_buf: [chat_value_max]u8 = undefined;
                var arena: text.Arena = .{ .buf = &arena_buf };
                const c = self.readChat(id, &arena) catch continue;
                if (filter.archived) |want| if (c.archived != want) continue;
                if (filter.project) |want| if (!std.mem.eql(u8, c.project, want)) continue;
                var words = std.mem.tokenizeScalar(u8, filter.title, ' ');
                const all = while (words.next()) |word| {
                    if (text.findFold(c.title, word) == null) break false;
                } else true;
                if (!all) continue;
                self.order[n] = .{ .id = id, .key = if (filter.order == .updated) c.updated_ms else c.created_ms, .pinned = filter.pinned_first and c.pinned };
                n += 1;
            }
            std.sort.pdq(Order, self.order[0..n], {}, newerFirst);
            return n;
        }

        fn newerFirst(_: void, a: Order, b: Order) bool {
            if (a.pinned != b.pinned) return a.pinned;
            if (a.key != b.key) return a.key > b.key;
            return a.id < b.id;
        }

        pub const List = struct { rows: []Chat, total: usize };

        /// Newest first. Rows from `offset` on, as many as `rows` holds;
        /// `total` counts every match. Reads no messages.
        pub fn listChats(self: *Self, filter: ChatFilter, offset: usize, rows: []Chat, arena: *text.Arena) Error!List {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            const total = try self.arrange(filter);
            const from = @min(offset, total);
            const n = @min(rows.len, total - from);
            for (rows[0..n], self.order[from..][0..n]) |*row, o| row.* = try self.readChat(o.id, arena);
            return .{ .rows = rows[0..n], .total = total };
        }

        // ── Messages ──

        fn useChat(self: *Self, id: u64) Error!void {
            if (self.chat_id == id and self.chat.is_open) return;
            self.releaseChat();
            var buf: [sys.path_max]u8 = undefined;
            try self.chat.open(try self.chatPath(&buf, id, ".log"));
            self.chat_id = id;
            var last: u64 = 0;
            for (self.chat.entries[0..self.chat.len]) |*e| {
                if (e.kind == @backingInt(Kind.message)) last = @max(last, try messageId(&self.chat, e));
            }
            self.next_message = last + 1;
            if (self.chat.wantsCompaction()) try self.chat.compact();
        }

        fn releaseChat(self: *Self) void {
            self.chat.close();
            self.chat_id = 0;
        }

        fn changeTime(self: *Self) i64 {
            self.last_change = @max(sys.unixMs(), self.last_change + 1);
            return self.last_change;
        }

        fn requireChat(self: *Self, id: u64) Error!void {
            if (!self.opened) return error.NotOpen;
            if (self.main.find(@backingInt(Kind.chat), &chatKey(id)) == null) return error.NotFound;
            try self.useChat(id);
        }

        fn messageId(log: *ChatLog, e: *const record_log.Entry) Error!u64 {
            var key: [record_log.max_key]u8 = undefined;
            const raw = try log.readKey(e, &key);
            if (raw.len != 8) return error.Damaged;
            return std.mem.readInt(u64, raw[0..8], .big);
        }

        fn messageCount(self: *const Self) u32 {
            var n: u32 = 0;
            for (self.chat.entries[0..self.chat.len]) |*e| n += @intFromBool(e.live and e.kind == @backingInt(Kind.message));
            return n;
        }

        /// What was wrong with this chat's file when it was opened.
        pub fn chatReport(self: *Self, id: u64) Error!record_log.Report {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.requireChat(id);
            return self.chat.report;
        }

        /// Append; returns the message's number once the disk has it.
        pub fn addMessage(self: *Self, chat_id: u64, message: Message) Error!u64 {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.requireChat(chat_id);
            var m = message;
            m.id = self.next_message;
            try self.writeMessage(m);
            self.next_message += 1;
            try self.touch(chat_id, m.model);
            return m.id;
        }

        /// Replace a message in place (edit, or the finished text of an
        /// answer first stored while it was being written).
        pub fn replaceMessage(self: *Self, chat_id: u64, message: Message) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.requireChat(chat_id);
            var key: [8]u8 = undefined;
            std.mem.writeInt(u64, &key, message.id, .big);
            if (self.chat.find(@backingInt(Kind.message), &key) == null) return error.NotFound;
            try self.writeMessage(message);
            try self.touch(chat_id, message.model);
            if (self.chat.wantsCompaction()) try self.chat.compact();
        }

        pub fn deleteMessage(self: *Self, chat_id: u64, id: u64) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.requireChat(chat_id);
            var key: [8]u8 = undefined;
            std.mem.writeInt(u64, &key, id, .big);
            if (self.chat.find(@backingInt(Kind.message), &key) == null) return error.NotFound;
            try self.chat.append(.{ .kind = @backingInt(Kind.message), .key = &key, .delete = true });
            try self.touch(chat_id, "");
        }

        fn writeMessage(self: *Self, m: Message) Error!void {
            if (m.model.len > std.math.maxInt(u16) or m.meta.len > record_log.max_value) return error.TooLarge;
            const created = if (m.created_ms == 0) sys.unixMs() else m.created_ms;
            var head: [message_head]u8 = @splat(0);
            head[0] = 1; // layout version
            head[1] = @backingInt(m.role);
            std.mem.writeInt(u16, head[2..4], @intCast(m.model.len), .little);
            std.mem.writeInt(u32, head[4..8], @intCast(m.meta.len), .little);
            std.mem.writeInt(u64, head[8..16], m.parent, .little);
            std.mem.writeInt(i64, head[16..24], created, .little);
            var key: [8]u8 = undefined;
            std.mem.writeInt(u64, &key, m.id, .big);
            try self.chat.append(.{ .kind = @backingInt(Kind.message), .key = &key, .parts = &.{ &head, m.model, m.meta, m.content }, .time_ms = created });
        }

        /// Refresh the list facts of a chat. Not worth a second wait for the
        /// disk: `useChat`'s caller can always count again.
        fn touch(self: *Self, id: u64, model: []const u8) Error!void {
            var arena_buf: [chat_value_max]u8 = undefined;
            var arena: text.Arena = .{ .buf = &arena_buf };
            var c = try self.readChat(id, &arena);
            c.updated_ms = @max(self.changeTime(), c.updated_ms + 1);
            c.messages = self.messageCount();
            if (model.len > 0) c.model = model;
            try self.writeChat(c, false);
        }

        pub fn countMessages(self: *Self, chat_id: u64) Error!usize {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.requireChat(chat_id);
            return self.messageCount();
        }

        /// Messages from position `offset` on (oldest first), as many whole
        /// ones as fit `rows` and `arena`. An empty result with messages left
        /// is error.TextFull: the next one alone is larger than the arena.
        /// A message damaged since the chat was opened is left out.
        pub fn readMessages(self: *Self, chat_id: u64, offset: usize, rows: []Message, arena: *text.Arena) Error![]Message {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.requireChat(chat_id);
            var n: usize = 0;
            var position: usize = 0;
            for (self.chat.entries[0..self.chat.len]) |*e| {
                if (!e.live or e.kind != @backingInt(Kind.message)) continue;
                defer position += 1;
                if (position < offset) continue;
                if (n == rows.len) break;
                if (e.value_len > arena.buf.len - arena.len) {
                    if (n == 0) return error.TextFull;
                    break;
                }
                const value = self.chat.read(e, arena.buf[arena.len..]) catch |err| if (err == error.Damaged) continue else return err;
                rows[n] = decodeMessage(try messageId(&self.chat, e), value) orelse continue;
                arena.len += value.len;
                n += 1;
            }
            return rows[0..n];
        }

        /// A new chat with the same history up to and including message
        /// `through` (0 for all). `scratch` must hold the largest message.
        pub fn forkChat(self: *Self, id: u64, through: u64, scratch: []u8) Error!u64 {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.requireChat(id);
            var arena_buf: [chat_value_max]u8 = undefined;
            var arena: text.Arena = .{ .buf = &arena_buf };
            var c = try self.readChat(id, &arena);
            c.forked_from = id;
            c.created_ms = 0;
            c.updated_ms = 0;
            c.pinned = false;
            // The source moves to the second slot, then the new chat opens in
            // the first.
            self.releaseChat();
            var buf: [sys.path_max]u8 = undefined;
            self.other.close();
            try self.other.open(try self.chatPath(&buf, id, ".log"));
            defer self.other.close();
            const new = try self.createLocked(c);
            errdefer self.finishDelete(new) catch {};
            for (self.other.entries[0..self.other.len]) |*e| {
                if (!e.live or e.kind != @backingInt(Kind.message)) continue;
                const mid = try messageId(&self.other, e);
                if (through != 0 and mid > through) continue;
                const value = try self.other.read(e, scratch);
                try self.writeMessage(decodeMessage(mid, value) orelse continue);
                self.next_message = mid + 1;
            }
            try self.touch(new, "");
            return new;
        }

        // ── Search ──

        /// Find messages that have every word of `needle`, in any order,
        /// newest chats first, one hit per message. Returns when `hits` is
        /// full, or with fewer after a while; call again with the same cursor
        /// until `cursor.done`. Case is ignored for ASCII letters only. One
        /// search at a time: a second one takes over the first one's order.
        pub fn search(self: *Self, needle: []const u8, cursor: *SearchCursor, hits: []Hit, cancel: ?*const Cancel) Error![]Hit {
            if (needle.len == 0 or needle.len > 1024) return error.TooLarge;
            if (std.mem.indexOfNone(u8, needle, " \t\r\n") == null) return error.TooLarge;
            var n: usize = 0;
            var looked: usize = 0;
            while (n < hits.len and !cursor.done) : (looked += 1) {
                if (n > 0 and looked >= 64) break;
                if (cancel) |c| if (c.requested()) return error.Cancelled;
                // Locked per chat, so a long search never holds up a write.
                self.mutex.lock();
                defer self.mutex.unlock();
                if (!self.opened) return error.NotOpen;
                if (!cursor.begun) {
                    cursor.begun = true;
                    cursor.total = try self.arrange(.{ .archived = null, .pinned_first = false });
                    for (self.search_order[0..cursor.total], self.order[0..cursor.total]) |*to, o| to.* = o.id;
                }
                if (cursor.chat >= cursor.total) {
                    cursor.done = true;
                    break;
                }
                const id = self.search_order[cursor.chat];
                n += self.searchChat(id, needle, cursor, hits[n..], cancel) catch |err| switch (err) {
                    error.Cancelled => return err,
                    else => blk: {
                        cursor.skipped += 1;
                        cursor.chat += 1;
                        cursor.message = 0;
                        break :blk 0;
                    },
                };
            }
            return hits[0..n];
        }

        fn searchChat(self: *Self, id: u64, needle: []const u8, cursor: *SearchCursor, hits: []Hit, cancel: ?*const Cancel) Error!usize {
            const log = if (self.chat_id == id and self.chat.is_open) &self.chat else &self.other;
            if (log == &self.other) {
                var buf: [sys.path_max]u8 = undefined;
                try log.open(try self.chatPath(&buf, id, ".log"));
            }
            defer self.other.close();
            var n: usize = 0;
            while (cursor.message < log.len) : (cursor.message += 1) {
                if (n == hits.len) return n; // the cursor stays here
                if (cancel) |c| if (c.requested()) return error.Cancelled;
                const e = &log.entries[cursor.message];
                if (!e.live or e.kind != @backingInt(Kind.message)) continue;
                if (try self.searchMessage(log, e, needle, &hits[n])) {
                    hits[n].chat = id;
                    hits[n].message = try messageId(log, e);
                    n += 1;
                }
            }
            cursor.chat += 1;
            cursor.message = 0;
            return n;
        }

        fn searchMessage(self: *Self, log: *ChatLog, e: *const record_log.Entry, needle: []const u8, hit: *Hit) Error!bool {
            var head: [message_head]u8 = undefined;
            if ((try log.readPart(e, 0, &head)).len < head.len) return false;
            const start = message_head + std.mem.readInt(u16, head[2..4], .little) + std.mem.readInt(u32, head[4..8], .little);
            // The words still to be found, and the first place one was.
            var words: [16][]const u8 = undefined;
            var words_n: usize = 0;
            var longest: usize = 1;
            var it = std.mem.tokenizeAny(u8, needle, " \t\r\n");
            while (it.next()) |word| {
                if (words_n == words.len) break;
                words[words_n] = word;
                words_n += 1;
                longest = @max(longest, word.len);
            }
            var first: ?u32 = null;
            var at: u32 = start;
            while (at < e.value_len) {
                const part = try log.readPart(e, at, &self.window);
                var k: usize = 0;
                while (k < words_n) if (text.findFold(part, words[k])) |i| {
                    first = @min(first orelse std.math.maxInt(u32), at + @as(u32, @intCast(i)));
                    words_n -= 1;
                    words[k] = words[words_n];
                } else {
                    k += 1;
                };
                if (words_n == 0) {
                    // A few words around the match, on character boundaries.
                    const found = first.?;
                    const from = @max(start, found -| 40);
                    const around = try log.readPart(e, from, &hit.snippet_buf);
                    var s: []const u8 = around;
                    while (s.len > 0 and s[0] & 0xC0 == 0x80) s = s[1..];
                    s = text.utf8Prefix(s, if (from + around.len < e.value_len) s.len -| 4 else s.len);
                    std.mem.copyForwards(u8, hit.snippet_buf[0..s.len], s);
                    hit.snippet_len = @intCast(s.len);
                    hit.offset = found - start;
                    hit.role = @fromBackingInt(head[1]);
                    return true;
                }
                if (at + part.len >= e.value_len) break;
                at += @intCast(part.len - (longest - 1));
            }
            return false;
        }

        /// Rewrite the main log and drop what was replaced or deleted.
        pub fn compact(self: *Self) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened) return error.NotOpen;
            try self.main.compact();
        }
    };
}

fn encodeChat(c: Chat, out: []u8) ?[]const u8 {
    var w = json.Writer.init(out);
    w.beginObject();
    w.field("title", c.title);
    w.field("model", c.model);
    w.field("project", c.project);
    w.field("section", c.section);
    w.key("created");
    w.int(c.created_ms);
    w.key("updated");
    w.int(c.updated_ms);
    w.key("messages");
    w.int(c.messages);
    var hex: [16]u8 = undefined;
    w.field("forked_from", std.fmt.bufPrint(&hex, "{x}", .{c.forked_from}) catch unreachable);
    inline for (.{ "pinned", "archived", "unread", "favourite" }) |name| {
        w.key(name);
        w.boolean(@field(c, name));
    }
    w.field("extra", c.extra);
    w.endObject();
    return if (w.overflow) null else w.bytes();
}

fn decodeChat(id: u64, value: []const u8, arena: *text.Arena) ?Chat {
    var c: Chat = .{ .id = id };
    var r = json.Reader.init(value);
    if (r.next().kind != .begin_object) return null;
    while (true) {
        const k = r.next();
        if (k.kind == .end_object) return c;
        if (k.kind != .string) return null;
        const key = r.str(k);
        const v = r.next();
        inline for (.{ "title", "model", "project", "section", "extra" }) |name| {
            if (v.kind == .string and std.mem.eql(u8, key, name)) @field(c, name) = arena.addJson(r.str(v)) catch return null;
        }
        inline for (.{ "pinned", "archived", "unread", "favourite" }) |name| {
            if (std.mem.eql(u8, key, name)) @field(c, name) = v.kind == .true_;
        }
        if (v.kind == .number) {
            const n = std.fmt.parseInt(i64, r.str(v), 10) catch 0;
            if (std.mem.eql(u8, key, "created")) c.created_ms = n;
            if (std.mem.eql(u8, key, "updated")) c.updated_ms = n;
            if (std.mem.eql(u8, key, "messages")) c.messages = std.math.cast(u32, n) orelse 0;
        }
        if (v.kind == .string and std.mem.eql(u8, key, "forked_from")) c.forked_from = std.fmt.parseInt(u64, r.str(v), 16) catch 0;
        // Fields added by later versions are skipped.
        _ = r.skip(v) orelse return null;
    }
}

fn decodeMessage(id: u64, value: []const u8) ?Message {
    if (value.len < message_head or value[0] != 1) return null;
    const model_len: usize = std.mem.readInt(u16, value[2..4], .little);
    const meta_len: usize = std.mem.readInt(u32, value[4..8], .little);
    const rest = value[message_head..];
    if (model_len + meta_len > rest.len) return null;
    return .{
        .id = id,
        .role = @fromBackingInt(@intCast(value[1])),
        .parent = std.mem.readInt(u64, value[8..16], .little),
        .created_ms = std.mem.readInt(i64, value[16..24], .little),
        .model = rest[0..model_len],
        .meta = rest[model_len..][0..meta_len],
        .content = rest[model_len + meta_len ..],
    };
}
