//! Lets AI steps use tool servers (MCP): the `runner.ToolServers` of an app.
//!
//! A server started by a command is a program on this computer, outside the
//! sandbox. It starts only after the app's `may_start` said yes to exactly
//! this command; without that function no command is ever started. Keys come
//! from the app's secret store by name and go to their own server only.
//!
//! One call runs at a time: servers answer in order anyway.
const std = @import("std");
const worker = @import("worker_thread");
const services = @import("studio_services");
const tools = @import("studio_tools");
const rows = @import("rows.sig");
const recipe = @import("recipe.sig");
const runner = @import("runner.sig");
const Secret = services.secrets.Secret;
const Cancel = services.http_stream.Cancel;
const Value = rows.Value;

pub const Command = struct { name: []const u8, program: []const u8, args: []const []const u8 };
pub const Host = struct {
    ctx: *anyopaque,
    /// The user allowed this program with these arguments.
    may_start: ?*const fn (ctx: *anyopaque, command: *const Command) bool = null,
    /// Fill in the key of this name; false: there is none.
    secret: ?*const fn (ctx: *anyopaque, name: []const u8, out: *Secret) bool = null,
};

/// Large (each server about 2 `message` and 2 MB): static storage. Call
/// `init` first and `close` at the end of a run.
pub fn Servers(comptime count: usize, comptime message: usize) type {
    return struct {
        const Self = @This();
        const Client = tools.mcp.Client(message);
        const Slot = struct {
            client: Client = .{},
            /// Of its entry in the settings.
            hash: u64 = 0,
            token: Secret = .{},
            args: [64][]const u8 = undefined,
            vars: [32]tools.child.Var = undefined,
            text: [32 << 10]u8 = undefined,
        };
        host: Host,
        slots: [count]Slot,
        used: usize,
        registry: tools.registry.Registry(256, 1 << 20),
        lock: worker.Mutex,

        pub fn init(s: *Self, host: Host) void {
            s.host = host;
            for (&s.slots) |*x| x.* = .{};
            s.used = 0;
            s.registry = .{};
            s.lock = .{};
        }
        /// Ends the servers it started, and forgets the keys.
        pub fn close(s: *Self) void {
            for (s.slots[0..s.used]) |*x| {
                x.client.close();
                x.token.wipe();
                std.crypto.secureZero(u8, &x.text);
            }
            s.used = 0;
            s.registry.dropServers();
        }
        pub fn engine(s: *Self) runner.ToolServers {
            return .{ .ctx = s, .list = list, .call = call };
        }

        fn say(out: []u8, comptime fmt: []const u8, args: anytype) runner.ToolReply {
            return .{ .ok = false, .text = std.fmt.bufPrint(out, fmt, args) catch "The tool servers cannot be used." };
        }
        fn limits(settings: []const u8, cancel: *const Cancel) tools.mcp.Options {
            const seconds = std.math.clamp(rows.get(settings, "timeout").float() orelse 60, 1, 3600);
            const ms: u32 = @intFromFloat(seconds * 1000);
            return .{ .timeout_ms = ms, .max_ms = ms, .cancel = cancel };
        }

        fn list(ctx: *anyopaque, settings: []const u8, cancel: *const Cancel, out: []u8) runner.ToolReply {
            const s: *Self = @ptrCast(@alignCast(ctx));
            s.lock.lock();
            defer s.lock.unlock();
            var it = rows.get(settings, "servers").items();
            while (it.next()) |entry| {
                const hash = std.hash.Wyhash.hash(1, entry.raw);
                if (s.slotOf(hash) != null) continue;
                var room: [200]u8 = undefined;
                const name = shown(entry.get("name"), &room);
                if (s.used == count) return say(out, "At most {d} tool servers can be used in one run.", .{count});
                const slot = &s.slots[s.used];
                slot.hash = hash;
                s.used += 1;
                const mark = .{ s.registry.len, s.registry.used };
                const why: ?[]const u8 = blk: {
                    if (s.open(slot, entry)) |no| break :blk no;
                    const got = slot.client.addTools(&s.registry, limits(settings, cancel)) catch |err| break :blk tools.mcp.explain(err);
                    if (got.count == 0) break :blk if (got.left_out > 0) got.reason else "It offers no tools.";
                    break :blk null;
                };
                if (why) |no| {
                    // Tried again from the start the next time.
                    slot.client.close();
                    slot.token.wipe();
                    s.used -= 1;
                    s.registry.len = mark[0];
                    s.registry.used = mark[1];
                    return say(out, "{s}: {s}", .{ name, no });
                }
            }
            const Pick = struct { s: *Self, settings: []const u8 };
            const text = s.registry.writeDefinitions(Pick{ .s = s, .settings = settings }, struct {
                fn f(p: Pick, t: *const tools.registry.Tool) bool {
                    return p.s.allowed(p.settings, t);
                }
            }.f, out) catch return say(out, "The definitions of the tools are too long.", .{});
            if (text.len <= 2) return say(out, "None of the servers has one of the tools you allow.", .{});
            return .{ .ok = true, .text = text };
        }

        fn call(ctx: *anyopaque, settings: []const u8, name: []const u8, arguments: []const u8, cancel: *const Cancel, out: []u8) runner.ToolReply {
            const s: *Self = @ptrCast(@alignCast(ctx));
            s.lock.lock();
            defer s.lock.unlock();
            const tool = s.registry.find(name) orelse return say(out, "There is no tool of this name.", .{});
            if (!s.allowed(settings, tool)) return say(out, "This tool is not allowed here.", .{});
            const plain = tools.json.canonicalObject(arguments, out[0 .. out.len / 2]) catch return say(out, "The arguments are not a JSON object.", .{});
            const rest = out[plain.len..];
            if (tools.registry.mismatch(tool.parameters, plain, rest)) |why| return .{ .ok = false, .text = why };
            const got = s.slots[tool.server - 1].client.callTool(tool, plain, limits(settings, cancel)) catch |err| return say(rest, "{s}", .{tools.mcp.explain(err)});
            const more = "\n[The rest was left out.]";
            const kept = rows.cut(got.text, rest.len -| more.len);
            const whole = kept.len == got.text.len and got.complete;
            const end = if (whole) "" else more;
            @memcpy(rest[0..kept.len], kept);
            @memcpy(rest[kept.len..][0..end.len], end);
            return .{ .ok = got.ok, .text = rest[0 .. kept.len + end.len] };
        }

        fn slotOf(s: *Self, hash: u64) ?usize {
            for (s.slots[0..s.used], 0..) |*x, i| if (x.hash == hash) return i;
            return null;
        }
        /// Of a server of this step, and on its list of tools.
        fn allowed(s: *Self, settings: []const u8, t: *const tools.registry.Tool) bool {
            if (t.server == 0 or t.server > s.used) return false;
            var it = rows.get(settings, "servers").items();
            const here = while (it.next()) |entry| {
                if (std.hash.Wyhash.hash(1, entry.raw) == s.slots[t.server - 1].hash) break true;
            } else false;
            const only = rows.get(settings, "allow");
            var any = only.items();
            return here and (any.next() == null or recipe.listHas(only, t.name) or recipe.listHas(only, t.remote_name));
        }
        fn shown(v: Value, room: []u8) []const u8 {
            var a: rows.Arena = .{ .buf = room };
            const t = a.string(v) catch "";
            return if (t.len > 0) t else "A tool server";
        }

        /// Prepares the connection; nothing starts yet. The answer is why not.
        fn open(s: *Self, slot: *Slot, e: Value) ?[]const u8 {
            return s.fill(slot, e) catch "Its settings are too long.";
        }
        fn fill(s: *Self, slot: *Slot, e: Value) error{TextFull}!?[]const u8 {
            var a: rows.Arena = .{ .buf = &slot.text };
            const name = try a.string(e.get("name"));
            const id: u32 = @intCast(s.used);
            const url = try a.string(e.get("url"));
            if (url.len > 0) {
                slot.token.len = 0;
                const key = try a.string(e.get("key"));
                if (key.len > 0 and !s.secret(key, &slot.token)) return "Its key is not in the secret store.";
                slot.client.init(.{ .id = id, .name = name, .transport = .{ .http = .{ .url = url, .token = if (key.len > 0) &slot.token else null } } });
                return null;
            }
            const program = try a.string(e.get("command"));
            if (program.len < 3 or program[1] != ':') return "Give the whole path of its program.";
            var n: usize = 0;
            var it = e.get("args").items();
            while (it.next()) |x| : (n += 1) {
                if (n == slot.args.len) return error.TextFull;
                slot.args[n] = try a.string(x);
            }
            const args = slot.args[0..n];
            const ask = s.host.may_start orelse return "Starting programs as tool servers is not possible here.";
            if (!ask(s.host.ctx, &.{ .name = name, .program = program, .args = args })) return "You have not allowed this program to start.";
            n = 0;
            it = e.get("env").items();
            while (it.next()) |x| : (n += 1) {
                if (n == slot.vars.len) return error.TextFull;
                var one: Secret = .{};
                defer one.wipe();
                if (!s.secret(try a.string(x.get("secret")), &one)) return "One of its keys is not in the secret store.";
                slot.vars[n] = .{ .name = try a.string(x.get("name")), .value = try a.add(one.reveal()) };
            }
            slot.client.init(.{ .id = id, .name = name, .transport = .{ .stdio = .{ .program = program, .args = args, .directory = services.sys.dirName(program), .environment = slot.vars[0..n] } } });
            return null;
        }
        fn secret(s: *Self, name: []const u8, out: *Secret) bool {
            const f = s.host.secret orelse return false;
            return name.len > 0 and f(s.host.ctx, name, out);
        }
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const net = services.net_socket;
const T = struct {
    var servers: Servers(2, 1 << 16) = undefined;
    var asked: usize = 0;
    var out: [1 << 16]u8 = undefined;
    var cancel: Cancel = .{};
    var listener: net.Listener = .{};
    var stop: Cancel = .{};
    var saw_key = false;

    fn no(_: *anyopaque, _: *const Command) bool {
        asked += 1;
        return false;
    }
    fn key(_: *anyopaque, name: []const u8, s: *Secret) bool {
        if (!std.mem.eql(u8, name, "mine")) return false;
        @memcpy(s.buf[0..6], "tok-77");
        s.len = 6;
        return true;
    }
    /// An older tool server with two tools.
    fn serve(_: ?*anyopaque) void {
        while (!stop.requested()) {
            if (!listener.waitReady(20)) continue;
            const got = listener.accept() orelse continue;
            var stream: net.Stream = .{ .fd = got.fd, .cancel = &stop };
            var buf: [8192]u8 = undefined;
            var n: usize = 0;
            const body = while (n < buf.len) {
                n += stream.read(buf[n..]) catch break "";
                const at = std.mem.find(u8, buf[0..n], "\r\n\r\n") orelse continue;
                const mark = std.ascii.findIgnoreCase(buf[0..at], "content-length: ") orelse break "";
                const line = buf[mark + 16 .. std.mem.findPos(u8, buf[0 .. at + 2], mark, "\r\n").?];
                const len = std.fmt.parseInt(usize, line, 10) catch break "";
                if (n >= at + 4 + len) break buf[at + 4 ..][0..len];
            } else "";
            if (std.mem.find(u8, buf[0..n], "Bearer tok-77") != null) saw_key = true;
            answer(&stream, body);
            stream.closeGently(300);
        }
    }
    fn answer(stream: *net.Stream, body: []const u8) void {
        const v: Value = .{ .raw = body };
        var a: [2048]u8 = undefined;
        var b: [2300]u8 = undefined;
        const m = v.get("method");
        const result = if (m.is("initialize"))
            "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"t\",\"version\":\"1\"}}"
        else if (m.is("tools/list"))
            "{\"tools\":[{\"name\":\"double\",\"description\":\"Twice\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"integer\"}},\"required\":[\"n\"]}},{\"name\":\"other\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}]}"
        else if (m.is("tools/call"))
            "{\"content\":[{\"type\":\"text\",\"text\":\"it is 42\"}]}"
        else if (v.get("id").kind() == .missing)
            return stream.writeAll("HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {}
        else
            return stream.writeAll("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
        const j = std.fmt.bufPrint(&a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ v.get("id").raw, result }) catch return;
        stream.writeAll(std.fmt.bufPrint(&b, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ j.len, j }) catch return) catch {};
    }
};

test "tool servers: programs need a yes, keys need a name" {
    T.servers.init(.{ .ctx = undefined });
    const e = T.servers.engine();
    const program = "{\"servers\":[{\"name\":\"files\",\"command\":\"C:\\\\x\\\\run.exe\",\"args\":[\"-a\"]}]}";
    try testing.expectEqualStrings("files: Starting programs as tool servers is not possible here.", e.list(e.ctx, program, &T.cancel, &T.out).text);
    T.servers.init(.{ .ctx = undefined, .may_start = T.no, .secret = T.key });
    try testing.expectEqualStrings("files: You have not allowed this program to start.", e.list(e.ctx, program, &T.cancel, &T.out).text);
    try testing.expectEqual(@as(usize, 1), T.asked);
    try testing.expectEqualStrings("a: Give the whole path of its program.", e.list(e.ctx, "{\"servers\":[{\"name\":\"a\",\"command\":\"run.exe\"}]}", &T.cancel, &T.out).text);
    try testing.expectEqualStrings("a: Its key is not in the secret store.", e.list(e.ctx, "{\"servers\":[{\"name\":\"a\",\"url\":\"https://b.test\",\"key\":\"none\"}]}", &T.cancel, &T.out).text);
    try testing.expect(!e.call(e.ctx, program, "x", "{}", &T.cancel, &T.out).ok);
}

test "tool servers: a server over http" {
    T.stop = .{};
    try T.listener.open(net.loopback_be, 0);
    var thread: worker.Thread = .{};
    try thread.start(T.serve, null);
    defer {
        T.stop.request();
        thread.join() catch {};
        T.listener.close();
    }
    T.servers.init(.{ .ctx = undefined, .secret = T.key });
    defer T.servers.close();
    const e = T.servers.engine();
    var b: [300]u8 = undefined;
    const settings = try std.fmt.bufPrint(&b, "{{\"servers\":[{{\"name\":\"math\",\"url\":\"http://127.0.0.1:{d}/mcp\",\"key\":\"mine\"}}],\"allow\":[\"double\"],\"timeout\":10}}", .{T.listener.port});
    const got = e.list(e.ctx, settings, &T.cancel, &T.out);
    errdefer std.debug.print("{s}\n", .{T.out[0..300]});
    try testing.expect(got.ok);
    try testing.expect(T.saw_key);
    try testing.expect(std.mem.find(u8, got.text, "double") != null and std.mem.find(u8, got.text, "other") == null);
    try testing.expectEqualStrings("it is 42", e.call(e.ctx, settings, "mcp__math__double", "{\"n\":21}", &T.cancel, &T.out).text);
    try testing.expect(!e.call(e.ctx, settings, "mcp__math__double", "{\"n\":\"x\"}", &T.cancel, &T.out).ok);
    try testing.expectEqualStrings("This tool is not allowed here.", e.call(e.ctx, settings, "mcp__math__other", "{}", &T.cancel, &T.out).text);
}
