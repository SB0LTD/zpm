//! Chats into the studio, from files the user picked: our own backup, the
//! exports of ChatGPT and Claude, Open WebUI, and lists of messages in the
//! forms of OpenAI, ShareGPT and Alpaca, as JSON, as lines of JSON, or in
//! the ZIP they came in.
//!
//! Each chat goes to a `Sink`, message by message, parents before answers,
//! with ids 1, 2, 3 ... in that order (what the store gives to a new chat).
//! A chat carries a fingerprint, so the sink can say that it has it already.
//! Nothing in a file is ever run, opened or fetched, and settings in a
//! backup's `extra` are handed over as data: the caller must not take
//! permissions from them.
const std = @import("std");
const services = @import("studio_services");
const values = @import("json_value.sig");
const parts = @import("chat_parts.sig");
const zip = @import("zip.sig");

const Value = values.Value;
const Message = services.store.Message;
const Attr = parts.Builder.Attr;

pub const Source = enum(u8) { backup, chatgpt, claude, open_webui, openai, sharegpt, alpaca, _ };

pub const Chat = struct {
    source: Source,
    /// The same for the same chat in a later export.
    fingerprint: u64,
    /// Fields as the store has them; `id` and `forked_from` are those of the
    /// backup, for the caller to translate.
    info: services.store.Chat,
};

pub const SinkError = error{ Cancelled, StoreFailed };

pub const Sink = struct {
    ctx: *anyopaque,
    /// False: this chat is here already.
    begin: *const fn (ctx: *anyopaque, chat: *const Chat) SinkError!bool,
    message: *const fn (ctx: *anyopaque, m: *const Message) SinkError!void,
    /// `leaf`: the message the other program showed last; 0 for the newest.
    /// `failed`: some of the chat could not be read, `dropped` messages.
    end: *const fn (ctx: *anyopaque, leaf: u64, dropped: u32) SinkError!void,
    /// Part of the file done, 0 to 1000.
    progress: ?*const fn (ctx: *anyopaque, permille: u32) bool = null,
};

pub const Report = struct {
    chats: u32 = 0,
    messages: u32 = 0,
    already_present: u32 = 0,
    /// Chats of which nothing could be read.
    failed: u32 = 0,
    /// Chats without a message.
    empty: u32 = 0,
    /// Messages that could not be read, in chats that otherwise came through.
    dropped: u32 = 0,
    /// Files in a ZIP that hold no chats.
    other_files: u32 = 0,
    /// Pictures and files that are only named in the export.
    missing_attachments: u32 = 0,
    source: ?Source = null,
};

pub const Error = SinkError || zip.Error || error{
    /// No JSON at all, or damaged.
    NotJson,
    /// JSON, but of no known program.
    UnknownFormat,
    BuffersTooSmall,
};

pub fn explain(err: Error) []const u8 {
    return switch (err) {
        error.NotJson => "The file is damaged, or is no chat export.",
        error.UnknownFormat => "The file is of a program that is not known.",
        error.Cancelled => "Stopped. What was imported so far stays.",
        error.StoreFailed => "The chats could not be saved.",
        error.ZipEncrypted => "The archive is protected with a password.",
        error.ZipTooLarge, error.BufferTooSmall, error.BuffersTooSmall => "The file is larger than can be imported at once.",
        else => "The archive is damaged.",
    };
}

pub const Node = struct {
    id: u64,
    parent: u64,
    value: Value,
    up: u32 = none,
    first: u32 = none,
    last: u32 = none,
    next: u32 = none,
    /// The number of the message this became, or that of the last one above.
    given: u32 = 0,
    seen: bool = false,

    const none: u32 = std.math.maxInt(u32);
};

pub const Memory = struct {
    /// One message at a time.
    text: []u8,
    /// Titles and names of the present chat.
    names: []u8,
    /// Messages of one chat.
    nodes: []Node,
    /// Twice as many as nodes or more; a power of two.
    table: []u32,
    /// A file out of a ZIP.
    unpack: []u8 = &.{},
};

pub fn Storage(comptime text: usize, comptime nodes: usize, comptime unpack: usize) type {
    return struct {
        text: [text]u8,
        names: [16 * 1024]u8,
        nodes: [nodes]Node,
        table: [std.math.ceilPowerOfTwoAssert(usize, nodes * 2)]u32,
        unpack: [unpack]u8,

        pub fn memory(s: *@This()) Memory {
            return .{ .text = &s.text, .names = &s.names, .nodes = &s.nodes, .table = &s.table, .unpack = &s.unpack };
        }
    };
}

pub fn read(bytes: []const u8, mem: Memory, sink: Sink, report: *Report) Error!void {
    if (!std.mem.startsWith(u8, bytes, "PK\x03\x04")) return readText(bytes, mem, sink, report);
    var a = try zip.Archive.open(bytes, 4 << 30);
    var it = a.iterator();
    var found = false;
    while (it.next()) |e| {
        if (!std.ascii.endsWithIgnoreCase(e.name, ".json") and !std.ascii.endsWithIgnoreCase(e.name, ".jsonl") and !std.ascii.endsWithIgnoreCase(e.name, ".ndjson")) {
            if (!std.mem.endsWith(u8, e.name, "/")) report.other_files += 1;
            continue;
        }
        const file = a.extract(e, mem.unpack) catch |err| switch (err) {
            error.ZipDamaged => {
                report.failed += 1;
                continue;
            },
            error.BufferTooSmall => return error.BuffersTooSmall,
            else => return err,
        };
        if (readText(file, mem, sink, report)) {
            found = true;
        } else |err| switch (err) {
            error.UnknownFormat, error.NotJson => report.other_files += 1,
            else => return err,
        }
    }
    if (!found) return error.UnknownFormat;
}

fn readText(raw: []const u8, mem: Memory, sink: Sink, report: *Report) Error!void {
    const bytes = std.mem.trim(u8, if (std.mem.startsWith(u8, raw, "\xEF\xBB\xBF")) raw[3..] else raw, " \t\r\n");
    if (bytes.len == 0) return error.NotJson;
    var r: Reader = .{ .m = mem, .sink = sink, .report = report, .file = bytes };
    if (values.valid(bytes)) {
        const top = Value.of(bytes);
        if (top.kind() == .object) {
            if (top.get("format").is("sb0-studio-chats")) {
                if ((top.get("version").int(u32) orelse 0) != 1) return error.UnknownFormat;
                return r.each(top.get("chats"), .backup);
            }
            for ([_][]const u8{ "conversations", "chats", "data" }) |k| {
                const list = top.get(k);
                if (list.kind() == .list) if (first(list)) |x| if (recognise(x)) |s| return r.each(list, s);
            }
            return r.one(top, recognise(top) orelse return error.UnknownFormat);
        }
        if (top.kind() != .list) return error.UnknownFormat;
        const x = first(top) orelse return error.UnknownFormat;
        // A bare list of messages is one chat.
        if (isMessage(x)) return r.list(top, .openai);
        return r.each(top, try r.kindOfList(top));
    }
    // One value a line.
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    const head = lines.next() orelse return error.NotJson;
    if (!values.valid(head)) return error.NotJson;
    if (isMessage(Value.of(head))) return r.lines(bytes);
    lines.reset();
    var any = false;
    while (lines.next()) |l| {
        try r.tell(l);
        const source = if (values.valid(l)) recognise(Value.of(l)) else null;
        if (source) |s| {
            any = true;
            try r.one(Value.of(l), s);
        } else report.failed += 1;
    }
    if (!any) return error.UnknownFormat;
}

fn first(list: Value) ?Value {
    var it = list.items();
    return it.next();
}

fn isMessage(v: Value) bool {
    return v.get("role").kind() == .string and (v.get("content").kind() != .missing or v.get("tool_calls").kind() == .list);
}

fn recognise(v: Value) ?Source {
    if (v.kind() != .object) return null;
    // llama.cpp: branches in a form of its own, not read yet.
    if (v.get("conv").kind() == .object) return null;
    if (v.get("mapping").kind() == .object) return .chatgpt;
    if (v.get("chat_messages").kind() == .list) return .claude;
    const chat = v.get("chat");
    if (chat.kind() == .object and (chat.get("history").kind() == .object or chat.get("messages").kind() == .list)) return .open_webui;
    if (v.get("messages").kind() == .list) return .openai;
    if (v.get("conversations").kind() == .list) return .sharegpt;
    if (v.get("instruction").kind() == .string and v.get("output").kind() == .string) return .alpaca;
    return null;
}

const Reader = struct {
    m: Memory,
    sink: Sink,
    report: *Report,
    file: []const u8,
    b: parts.Builder = undefined,
    names: values.Arena = undefined,
    /// Messages given for the present chat.
    given: u32 = 0,
    dropped: u32 = 0,
    count: usize = 0,
    /// The sink has a chat that has not ended.
    is_open: bool = false,
    next_id: u64 = 1,
    parent: u64 = 0,
    branching: bool = false,

    const Fail = SinkError || parts.Error;

    fn tell(r: *Reader, at: []const u8) Error!void {
        const f = r.sink.progress orelse return;
        const done = @intFromPtr(at.ptr) - @intFromPtr(r.file.ptr);
        if (!f(r.sink.ctx, @intCast(@as(u64, done) * 1000 / r.file.len))) return error.Cancelled;
    }

    /// Some exports begin with a chat that has lost its messages.
    fn kindOfList(_: *Reader, l: Value) Error!Source {
        var it = l.items();
        for (0..100) |_| if (recognise(it.next() orelse break)) |s| return s;
        return error.UnknownFormat;
    }

    fn each(r: *Reader, l: Value, source: Source) Error!void {
        var it = l.items();
        while (it.next()) |v| {
            try r.tell(v.raw);
            try r.one(v, source);
        }
    }

    fn open(r: *Reader, source: Source, id: Value, raw: []const u8, info: services.store.Chat) Error!bool {
        r.report.source = source;
        r.given = 0;
        r.dropped = 0;
        r.b = parts.Builder.init(r.m.text);
        var h = std.hash.Wyhash.init(@backingInt(source));
        h.update(if (id.raw.len > 2) id.raw else raw);
        const chat: Chat = .{ .source = source, .fingerprint = h.final(), .info = info };
        r.is_open = try r.sink.begin(r.sink.ctx, &chat);
        if (r.is_open) return true;
        r.report.already_present += 1;
        return false;
    }

    fn close(r: *Reader, leaf: u64) Error!void {
        r.is_open = false;
        try r.sink.end(r.sink.ctx, leaf, r.dropped);
        r.report.dropped += r.dropped;
        if (r.given > 0) r.report.chats += 1 else if (r.dropped > 0) r.report.failed += 1 else r.report.empty += 1;
    }

    fn one(r: *Reader, v: Value, source: Source) Error!void {
        r.names = .{ .buf = r.m.names };
        r.b = parts.Builder.init(r.m.text);
        const ok = switch (source) {
            .backup => r.backup(v),
            .chatgpt => r.tree(v, v, v.get("mapping"), .chatgpt),
            .claude => r.claude(v),
            .open_webui => blk: {
                const chat = v.get("chat");
                const all = chat.get("history").get("messages");
                break :blk if (all.kind() == .object) r.tree(v, chat, all, .open_webui) else r.listOf(v, chat.get("messages"), .openai);
            },
            .openai => r.listOf(v, v.get("messages"), .openai),
            .sharegpt => r.listOf(v, v.get("conversations"), .sharegpt),
            .alpaca => r.alpaca(v),
            else => unreachable,
        };
        ok catch |err| switch (err) {
            // Too large a chat for the memory given: said, and the next one.
            error.TextFull, error.TooManyParts, error.BuffersTooSmall => try r.failed(),
            else => |e| return @as(Error, @errorCast(e)),
        };
    }

    fn list(r: *Reader, l: Value, source: Source) Error!void {
        r.names = .{ .buf = r.m.names };
        r.listOf(l, l, source) catch |err| switch (err) {
            error.TextFull, error.TooManyParts, error.BuffersTooSmall => try r.failed(),
            else => |e| return @as(Error, @errorCast(e)),
        };
    }

    fn failed(r: *Reader) Error!void {
        r.report.failed += 1;
        if (!r.is_open) return;
        r.is_open = false;
        r.report.dropped += r.dropped + 1;
        try r.sink.end(r.sink.ctx, 0, r.dropped + 1);
    }

    /// One message a line is one chat.
    fn lines(r: *Reader, bytes: []const u8) Error!void {
        if (!try r.open(.openai, .{}, bytes, .{ .id = 0 })) return;
        r.start(false);
        var it = std.mem.tokenizeAny(u8, bytes, "\r\n");
        while (it.next()) |l| {
            if (!values.valid(l)) {
                r.dropped += 1;
                continue;
            }
            try r.guarded(Value.of(l), .openai);
        }
        try r.close(0);
    }

    /// A message that cannot be read costs that message.
    fn guarded(r: *Reader, v: Value, source: Source) SinkError!void {
        r.message(v, source) catch |err| switch (err) {
            error.TextFull, error.TooManyParts => {
                r.b.clear();
                r.dropped += 1;
            },
            else => |e| return @errorCast(e),
        };
    }

    // ── Giving messages ──

    const Head = struct { role: services.store.Role, created_ms: i64 = 0, model: []const u8 = "" };

    /// What the builder holds, as the answer to the message before.
    fn give(r: *Reader, h: Head) Fail!void {
        defer r.b.clear();
        if (r.b.n == 0) return;
        const d = try r.b.finish();
        try r.send(.{ .role = h.role, .created_ms = h.created_ms, .model = h.model, .content = d.content, .meta = d.meta, .parent = r.given });
    }

    fn send(r: *Reader, m_: Message) SinkError!void {
        var m = m_;
        m.id = r.next_id;
        m.parent = if (r.branching) r.parent else r.next_id - 1;
        try r.sink.message(r.sink.ctx, &m);
        r.parent = m.id;
        r.next_id += 1;
        r.given += 1;
        r.report.messages += 1;
    }
    fn start(r: *Reader, branching: bool) void {
        r.next_id = 1;
        r.parent = 0;
        r.branching = branching;
    }

    // ── Programs ──

    fn backup(r: *Reader, v: Value) (Error || Fail)!void {
        var info: services.store.Chat = .{
            .id = parseHex(v.get("id")),
            .forked_from = parseHex(v.get("forked_from")),
            .created_ms = v.get("created_ms").int(i64) orelse 0,
            .updated_ms = v.get("updated_ms").int(i64) orelse 0,
        };
        inline for (.{ "title", "model", "project", "section", "extra" }) |f| @field(info, f) = try r.names.string(v.get(f));
        inline for (.{ "pinned", "archived", "unread", "favourite" }) |f| @field(info, f) = v.get(f).boolean() orelse false;
        if (!try r.open(.backup, v.get("id"), v.raw, info)) return;
        r.start(true);
        // Ids are given anew without gaps; parents by the old ids.
        var it = v.get("messages").items();
        r.count = 0;
        const mask = r.m.table.len - 1;
        @memset(r.m.table, Node.none);
        const leaf = v.get("leaf").int(u64) orelse 0;
        var leaf_new: u64 = 0;
        while (it.next()) |m| {
            const id = m.get("id").int(u64) orelse 0;
            const up = m.get("parent").int(u64) orelse 0;
            r.parent = 0;
            if (up != 0) if (r.lookup(up, mask)) |n| {
                r.parent = r.m.nodes[n].given;
            };
            r.b.clear();
            const model = try r.field(m, "model");
            const meta = try r.field(m, "meta");
            const content = try r.field(m, "content");
            if (r.count == r.m.nodes.len) return error.BuffersTooSmall;
            try r.send(.{
                .role = @fromBackingInt(@intCast(m.get("role").int(u8) orelse 1)),
                .created_ms = m.get("created_ms").int(i64) orelse 0,
                .model = model,
                .meta = meta,
                .content = content,
            });
            if (id == leaf) leaf_new = r.parent;
            r.m.nodes[r.count] = .{ .id = id, .parent = up, .value = .{}, .given = @intCast(r.parent) };
            r.insert(r.count, mask);
            r.count += 1;
        }
        try r.close(leaf_new);
    }

    fn field(r: *Reader, m: Value, comptime name: []const u8) Fail![]const u8 {
        if (m.get(name ++ "_base64").escaped()) |raw| {
            const n = std.base64.standard.Decoder.calcSizeForSlice(raw) catch return "";
            const room = r.b.text.buf[r.b.text.len..];
            if (n > room.len) return error.TextFull;
            std.base64.standard.Decoder.decode(room[0..n], raw) catch return "";
            r.b.text.len += n;
            return room[0..n];
        }
        return r.b.text.string(m.get(name));
    }

    fn lookup(r: *Reader, id: u64, mask: usize) ?u32 {
        var i = std.hash.int(id) & mask;
        while (r.m.table[i] != Node.none) : (i = (i + 1) & mask) if (r.m.nodes[r.m.table[i]].id == id) return r.m.table[i];
        return null;
    }

    fn insert(r: *Reader, n: usize, mask: usize) void {
        var i = std.hash.int(r.m.nodes[n].id) & mask;
        while (r.m.table[i] != Node.none) : (i = (i + 1) & mask) {}
        r.m.table[i] = @intCast(n);
    }

    /// Messages by name, each naming its parent.
    fn tree(r: *Reader, outer: Value, chat: Value, map: Value, source: Source) (Error || Fail)!void {
        const id = firstOf(outer, &.{ "conversation_id", "id" });
        const info: services.store.Chat = .{
            .id = 0,
            .title = try r.names.string(firstOf(outer, &.{"title"})),
            .model = try r.names.string(outer.get("default_model_slug")),
            .created_ms = seconds(firstOf(outer, &.{ "create_time", "created_at" })),
            .updated_ms = seconds(firstOf(outer, &.{ "update_time", "updated_at" })),
            .archived = firstOf(outer, &.{ "is_archived", "archived" }).boolean() orelse false,
            .pinned = outer.get("pinned").boolean() orelse false,
        };
        if (!try r.open(source, id, map.raw, info)) return;
        r.start(true);
        const nodes = r.m.nodes;
        const mask = r.m.table.len - 1;
        @memset(r.m.table, Node.none);
        r.count = 0;
        var it = map.members();
        while (it.next()) |m| {
            if (r.count == nodes.len) return error.BuffersTooSmall;
            const up = firstOf(m.value, &.{ "parent", "parentId" });
            nodes[r.count] = .{ .id = nameHash(m.key), .parent = if (up.escaped()) |s| nameHash(s) else 0, .value = m.value };
            if (r.lookup(nodes[r.count].id, mask) == null) r.insert(r.count, mask);
            r.count += 1;
        }
        const all = nodes[0..r.count];
        for (all, 0..) |*n, i| {
            const up = (if (n.parent != 0) r.lookup(n.parent, mask) else null) orelse continue;
            if (up == i) continue;
            n.up = up;
            const p = &all[up];
            if (p.last == Node.none) p.first = @intCast(i) else all[p.last].next = @intCast(i);
            p.last = @intCast(i);
        }
        const wanted = firstOf(chat, &.{"current_node"}).escaped() orelse chat.get("history").get("currentId").escaped() orelse "";
        const want = if (wanted.len > 0) r.lookup(nameHash(wanted), mask) else null;
        // From each root down, without recursion.
        for (all, 0..) |*root, i| {
            if (root.up != Node.none or root.seen) continue;
            var at: u32 = @intCast(i);
            walk: while (true) {
                const n = &all[at];
                n.seen = true;
                r.parent = if (n.up == Node.none) 0 else all[n.up].given;
                try r.guarded(n.value, source);
                n.given = @intCast(r.parent);
                if (n.first != Node.none) {
                    at = n.first;
                    continue;
                }
                while (all[at].next == Node.none) {
                    at = all[at].up;
                    if (at == Node.none or at == i) break :walk;
                }
                at = all[at].next;
            }
        }
        // Messages whose parents run in a circle hang on nothing.
        for (all) |n| if (!n.seen) {
            r.dropped += 1;
        };
        try r.close(if (want) |n| all[n].given else 0);
    }

    fn claude(r: *Reader, v: Value) (Error || Fail)!void {
        const info: services.store.Chat = .{
            .id = 0,
            .title = try r.names.string(v.get("name")),
            .model = try r.names.string(v.get("model")),
            .created_ms = seconds(v.get("created_at")),
            .updated_ms = seconds(v.get("updated_at")),
        };
        const l = v.get("chat_messages");
        if (!try r.open(.claude, v.get("uuid"), l.raw, info)) return;
        // Newer exports name the message each one answers.
        const mask = r.m.table.len - 1;
        @memset(r.m.table, Node.none);
        r.count = 0;
        const x = first(l) orelse return r.close(0);
        r.start(x.get("parent_message_uuid").kind() == .string);
        var it = l.items();
        while (it.next()) |m| {
            if (r.branching) {
                r.parent = 0;
                if (m.get("parent_message_uuid").escaped()) |up| if (r.lookup(nameHash(up), mask)) |n| {
                    r.parent = r.m.nodes[n].given;
                };
            }
            try r.guarded(m, .claude);
            if (r.branching) {
                if (r.count == r.m.nodes.len) return error.BuffersTooSmall;
                r.m.nodes[r.count] = .{ .id = nameHash(m.get("uuid").escaped() orelse ""), .parent = 0, .value = .{}, .given = @intCast(r.parent) };
                if (r.lookup(r.m.nodes[r.count].id, mask) == null) r.insert(r.count, mask);
                r.count += 1;
            }
        }
        var leaf: u64 = 0;
        if (v.get("current_leaf_message_uuid").escaped()) |s| if (r.lookup(nameHash(s), mask)) |n| {
            leaf = r.m.nodes[n].given;
        };
        try r.close(leaf);
    }

    fn listOf(r: *Reader, v: Value, l: Value, source: Source) (Error || Fail)!void {
        const info: services.store.Chat = .{
            .id = 0,
            .title = try r.names.string(firstOf(v, &.{ "title", "name" })),
            .model = try r.names.string(v.get("model")),
            .created_ms = seconds(firstOf(v, &.{ "created_at", "create_time", "created" })),
            .updated_ms = seconds(firstOf(v, &.{ "updated_at", "update_time" })),
        };
        if (!try r.open(source, firstOf(v, &.{ "id", "conversation_id" }), v.raw, info)) return;
        r.start(false);
        // Some keep the instructions beside the list.
        if (v.get("system").kind() == .string and v.get("system").raw.len > 2) try r.simple(.system, v.get("system"));
        var it = l.items();
        while (it.next()) |m| try r.guarded(m, source);
        try r.close(0);
    }

    fn simple(r: *Reader, role: services.store.Role, v: Value) Fail!void {
        try r.b.begin(.text, &.{});
        _ = try r.b.text.string(v);
        r.b.endOrDrop();
        try r.give(.{ .role = role });
    }

    fn alpaca(r: *Reader, v: Value) (Error || Fail)!void {
        if (!try r.open(.alpaca, v.get("id"), v.raw, .{ .id = 0 })) return;
        r.start(false);
        try r.simple(.system, v.get("system"));
        var it = v.get("history").items();
        while (it.next()) |pair| {
            var two = pair.items();
            try r.simple(.user, two.next() orelse continue);
            try r.simple(.assistant, two.next() orelse continue);
        }
        try r.b.begin(.text, &.{});
        _ = try r.b.text.string(v.get("instruction"));
        if (v.get("input").raw.len > 2) {
            _ = try r.b.text.add("\n\n");
            _ = try r.b.text.string(v.get("input"));
        }
        r.b.endOrDrop();
        try r.give(.{ .role = .user });
        try r.simple(.assistant, v.get("output"));
        try r.close(0);
    }

    // ── One message ──

    fn message(r: *Reader, v: Value, source: Source) Fail!void {
        r.b.clear();
        var nb: [256]u8 = undefined;
        var a: values.Arena = .{ .buf = &nb };
        switch (source) {
            .chatgpt => {
                const m = v.get("message");
                if (m.kind() != .object) return;
                const meta = m.get("metadata");
                if (meta.get("is_visually_hidden_from_conversation").boolean() orelse false) return;
                const author = m.get("author");
                const role = roleOf(author.get("role"));
                const h: Head = .{
                    .role = role,
                    .created_ms = seconds(m.get("create_time")),
                    .model = a.string(meta.get("model_slug")) catch "",
                };
                const c = m.get("content");
                const recipient = m.get("recipient");
                if (role == .tool) {
                    try r.b.begin(.tool_result, &.{.{ "name", author.get("name") }});
                    try r.chatgptText(c);
                    r.b.endOrDrop();
                } else if (role == .assistant and recipient.kind() == .string and !recipient.is("all")) {
                    try r.b.begin(.tool_call, &.{.{ "name", recipient }});
                    try r.chatgptText(c);
                    r.b.endOrDrop();
                } else if (c.get("content_type").is("thoughts")) {
                    var it = c.get("thoughts").items();
                    while (it.next()) |t| {
                        try r.b.begin(.reasoning, &.{});
                        _ = try r.b.text.string(t.get("content"));
                        r.b.endOrDrop();
                    }
                } else if (c.get("content_type").is("reasoning_recap") or c.get("content_type").is("user_editable_context") or c.get("content_type").is("model_editable_context")) {
                    return;
                } else {
                    try r.b.begin(.text, &.{});
                    try r.chatgptText(c);
                    r.b.endOrDrop();
                    if (r.b.n > 0 and r.b.heads[r.b.n - 1].len == 0) r.b.n -= 1;
                    var it = meta.get("attachments").items();
                    while (it.next()) |f| try r.attachment(f.get("name"), f.get("mime_type"), .{});
                }
                try r.give(h);
            },
            .claude => {
                const role: services.store.Role = if (v.get("sender").is("human")) .user else .assistant;
                const h: Head = .{ .role = role, .created_ms = seconds(v.get("created_at")) };
                const c = v.get("content");
                if (first(c) == null) {
                    try r.b.begin(.text, &.{});
                    _ = try r.b.text.string(v.get("text"));
                    r.b.endOrDrop();
                } else try r.blocks(c, h);
                inline for (.{ "attachments", "files" }) |k| {
                    var it = v.get(k).items();
                    while (it.next()) |f| try r.attachment(f.get("file_name"), f.get("file_type"), f.get("extracted_content"));
                }
                try r.give(h);
            },
            .sharegpt => {
                const from = firstOf(v, &.{ "from", "role" });
                const value = firstOf(v, &.{ "value", "content" });
                if (from.is("function_call")) {
                    // {"name", "arguments"} as text.
                    try r.b.begin(.tool_call, &.{});
                    _ = try r.b.text.string(value);
                    r.b.endOrDrop();
                    return r.give(.{ .role = .assistant });
                }
                const role: services.store.Role = if (from.is("gpt") or from.is("chatgpt") or from.is("bing") or from.is("bard")) .assistant else if (from.is("human")) .user else if (from.is("observation") or from.is("function_response")) .tool else roleOf(from);
                try r.b.begin(if (role == .tool) .tool_result else .text, &.{});
                _ = try r.b.text.string(value);
                r.b.endOrDrop();
                try r.give(.{ .role = role });
            },
            else => {
                const role = roleOf(v.get("role"));
                const h: Head = .{
                    .role = role,
                    .created_ms = seconds(firstOf(v, &.{ "timestamp", "created_at", "create_time" })),
                    .model = a.string(v.get("model")) catch "",
                };
                const thought = firstOf(v, &.{ "reasoning_content", "reasoning" });
                if (thought.kind() == .string) {
                    try r.b.begin(.reasoning, &.{});
                    _ = try r.b.text.string(thought);
                    r.b.endOrDrop();
                }
                const c = v.get("content");
                if (role == .tool) {
                    try r.b.begin(.tool_result, &.{ .{ "id", v.get("tool_call_id") }, .{ "name", v.get("name") } });
                    try r.anyText(c);
                    r.b.endOrDrop();
                } else if (c.kind() == .list) {
                    try r.blocks(c, h);
                } else {
                    try r.b.begin(.text, &.{});
                    try r.anyText(c);
                    r.b.endOrDrop();
                }
                var it = v.get("tool_calls").items();
                while (it.next()) |t| {
                    const f = t.get("function");
                    try r.b.begin(.tool_call, &.{ .{ "id", t.get("id") }, .{ "name", f.get("name") } });
                    const args = f.get("arguments");
                    if (args.kind() == .string) {
                        _ = try r.b.text.string(args);
                    } else _ = try r.b.text.add(args.raw);
                    r.b.endOrDrop();
                }
                var files = v.get("files").items();
                while (files.next()) |f| try r.attachment(f.get("name"), f.get("type"), .{});
                try r.give(h);
            },
        }
    }

    fn attachment(r: *Reader, name: Value, kind: Value, text: Value) Fail!void {
        const t = kind.escaped() orelse "";
        const image = std.mem.startsWith(u8, t, "image");
        if (text.raw.len <= 2) r.report.missing_attachments += 1;
        try r.b.begin(if (image) .image else .file, &.{ .{ "name", name }, .{ "type", kind } });
        _ = try r.b.text.string(text);
        r.b.endOrDrop();
    }

    /// Lists of typed pieces, in the forms of OpenAI and Claude. A tool's
    /// result stands as a message of its own in the studio.
    fn blocks(r: *Reader, l: Value, h: Head) Fail!void {
        var it = l.items();
        while (it.next()) |x| {
            if (x.kind() == .string) {
                try r.b.begin(.text, &.{});
                _ = try r.b.text.string(x);
                r.b.endOrDrop();
                continue;
            }
            const t = x.get("type");
            if (t.is("thinking") or t.is("reasoning")) {
                try r.b.begin(.reasoning, &.{});
                _ = try r.b.text.string(firstOf(x, &.{ "thinking", "text" }));
                r.b.endOrDrop();
            } else if (t.is("tool_use")) {
                try r.b.begin(.tool_call, &.{ .{ "id", x.get("id") }, .{ "name", x.get("name") } });
                _ = try r.b.text.add(x.get("input").raw);
                r.b.endOrDrop();
            } else if (t.is("tool_result")) {
                try r.give(h);
                try r.b.begin(.tool_result, &.{ .{ "id", x.get("tool_use_id") }, .{ "name", x.get("name") } });
                try r.anyText(x.get("content"));
                r.b.endOrDrop();
                try r.give(.{ .role = .tool, .created_ms = h.created_ms });
            } else if (t.is("image_url") or t.is("image") or t.is("input_image")) {
                try r.attachment(Value.of("\"image\""), Value.of("\"image\""), .{});
            } else if (t.is("file") or t.is("input_file")) {
                try r.attachment(firstOf(x.get("file"), &.{"filename"}), .{}, .{});
            } else if (x.get("text").kind() == .string) {
                try r.b.begin(.text, &.{});
                _ = try r.b.text.string(x.get("text"));
                r.b.endOrDrop();
            }
        }
    }

    /// A string, or the strings of a list.
    fn anyText(r: *Reader, v: Value) Fail!void {
        if (v.kind() == .string) {
            _ = try r.b.text.string(v);
            return;
        }
        var it = v.items();
        while (it.next()) |x| _ = try r.b.text.string(if (x.kind() == .string) x else x.get("text"));
    }

    fn chatgptText(r: *Reader, c: Value) Fail!void {
        const at = r.b.text.len;
        if (c.get("parts").kind() == .list) {
            var it = c.get("parts").items();
            var n: usize = 0;
            while (it.next()) |p| {
                if (p.kind() == .string or p.get("text").kind() == .string) {
                    if (n > 0) _ = try r.b.text.add("\n");
                    _ = try r.b.text.string(if (p.kind() == .string) p else p.get("text"));
                    n += 1;
                } else if (p.kind() == .object) r.report.missing_attachments += 1;
            }
        } else if (c.get("text").kind() == .string) {
            _ = try r.b.text.string(c.get("text"));
        } else _ = try r.b.text.string(c.get("result"));
        r.b.text.len = at + stripMarks(r.b.text.buf[at..r.b.text.len]);
    }
};

/// ChatGPT marks sources in its text with private characters around a code:
/// U+E200 ... U+E201. They mean nothing outside it.
fn stripMarks(s: []u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "\u{E200}")) {
            const window = s[i..@min(s.len, i + 2048)];
            if (std.mem.find(u8, window, "\u{E201}")) |end| {
                i += end + 3;
                continue;
            }
        }
        s[n] = s[i];
        n += 1;
        i += 1;
    }
    return n;
}

fn roleOf(v: Value) services.store.Role {
    if (v.is("assistant") or v.is("model") or v.is("bot")) return .assistant;
    if (v.is("system") or v.is("developer")) return .system;
    if (v.is("tool") or v.is("function")) return .tool;
    return .user;
}

fn firstOf(v: Value, keys: []const []const u8) Value {
    for (keys) |k| {
        const x = v.get(k);
        if (x.kind() != .missing and x.kind() != .null_) return x;
    }
    return .{};
}

/// Seconds, milliseconds or an ISO time, to milliseconds.
fn seconds(v: Value) i64 {
    if (v.escaped()) |s| return (services.text.parseIsoTime(s) orelse 0) * 1000;
    const x = v.float() orelse return 0;
    if (x < 0 or x > 1e15) return 0;
    return @trunc(if (x > 1e11) x else x * 1000);
}

fn nameHash(s: []const u8) u64 {
    return std.hash.Wyhash.hash(0, s) | 1;
}

fn parseHex(v: Value) u64 {
    return std.fmt.parseInt(u64, v.escaped() orelse return 0, 16) catch 0;
}
