//! Client for Model Context Protocol servers, over a local program's pipes
//! or over HTTP.
//!
//! Speaks revision 2026-07-28 (every request stands alone, `server/discover`)
//! and, for servers that do not know it, 2025-11-25 and older with their
//! `initialize` handshake.
//!
//! Everything a server sends is untrusted: names, descriptions, results and
//! error texts are cleaned of invisible characters, bounded, and only ever
//! data. A server cannot start anything here: it gets no answer to requests
//! of its own except "not supported". A local server runs as the user,
//! outside the sandbox; the app must say so when one is added.
//!
//! A call that was sent and got no answer is never sent again by itself: it
//! may have done its work.
const std = @import("std");
const services = @import("studio_services");
const child_mod = @import("child.sig");
const json = @import("json.sig");
const registry = @import("registry.sig");
const http_stream = services.http_stream;
const net = services.net_socket;
const sys = services.sys;
const text = services.text;

pub const modern = "2026-07-28";
const legacy_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };

pub const Error = error{
    NotFound,
    StartFailed,
    ConnectFailed,
    InsecureUrl,
    NeedsSignIn,
    /// Neither side knows a version of the other.
    Version,
    /// The connection ended; the call may or may not have run.
    Closed,
    Timeout,
    Cancelled,
    BadMessage,
    TooBig,
    /// The server answered with an error; see `problem`.
    Refused,
    /// Too soon after a failure; see `retry_at_ms`.
    Waiting,
    NotSupported,
};

pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.NotFound => "The server's program or address was not found.",
        error.StartFailed => "The server's program could not be started.",
        error.ConnectFailed => "The server cannot be reached.",
        error.InsecureUrl => "The address must be https, or http on this computer.",
        error.NeedsSignIn => "The server wants a sign-in or refused the token.",
        error.Version => "The server speaks no protocol version that is known here.",
        error.Closed => "The connection to the server ended. It is not known whether the call was carried out.",
        error.Timeout => "The server took too long. It is not known whether the call was carried out.",
        error.Cancelled => "Stopped.",
        error.BadMessage => "The server sent something that is not valid.",
        error.TooBig => "The server's answer is too big.",
        error.Refused => "The server refused the request.",
        error.Waiting => "The server failed just now. It is tried again shortly.",
        else => "The server does not support this.",
    };
}

pub const Config = struct {
    /// Not 0; stays the same as long as the entry exists.
    id: u32,
    /// Short name for tool names and the screen.
    name: []const u8,
    transport: union(enum) {
        stdio: struct {
            /// Absolute path. Nothing is looked up or passed to a shell.
            program: []const u8,
            args: []const []const u8 = &.{},
            directory: []const u8,
            /// Added to the few variables Windows itself needs.
            environment: []const child_mod.Var = &.{},
        },
        http: struct {
            url: []const u8,
            /// Sent to this address only, never along a redirect.
            token: ?*const services.secrets.Secret = null,
            /// Sent with every request; one `validHeader` refuses is not.
            headers: []const child_mod.Var = &.{},
        },
    },
    roots_fn: @FieldType(http_stream.Options, "roots_fn") = null,

    /// Changes when the server becomes another one: remembered approvals of
    /// its tools end.
    pub fn fingerprint(self: *const Config) u64 {
        var h = std.hash.Wyhash.init(self.id);
        switch (self.transport) {
            .stdio => |s| {
                h.update("stdio");
                h.update(s.program);
                for (s.args) |a| {
                    h.update("\x00");
                    h.update(a);
                }
                h.update("\x01");
                h.update(s.directory);
                for (s.environment) |v| {
                    h.update("\x00");
                    h.update(v.name);
                    h.update("=");
                    h.update(v.value);
                }
            },
            .http => |s| {
                h.update("http");
                h.update(s.url);
                // (their values may be keys that change)
                for (s.headers) |v| {
                    h.update("\x00");
                    h.update(v.name);
                }
            },
        }
        return h.final();
    }
};

/// Whether a header a person wrote may go along: one line of visible letters
/// under a name that the protocol and the connection do not use themselves.
/// The login goes as `token` and not here.
pub fn validHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0 or name.len > 100 or value.len > 4000) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    for (value) |c| if (c < 0x20 or c > 0x7e) return false;
    if (std.ascii.startsWithIgnoreCase(name, "mcp-") or std.ascii.startsWithIgnoreCase(name, "proxy-") or std.ascii.startsWithIgnoreCase(name, "sec-")) return false;
    for ([_][]const u8{ "accept", "authorization", "connection", "content-length", "content-type", "cookie", "host", "te", "trailer", "transfer-encoding", "accept-encoding", "upgrade", "expect", "origin", "user-agent" }) |own| if (text.eqlFold(name, own)) return false;
    return true;
}

pub const Progress = struct {
    ctx: *anyopaque,
    /// `total` 0: unknown. The message is cleaned.
    report: *const fn (ctx: *anyopaque, done: f64, total: f64, message: []const u8) void,
};

pub const Options = struct {
    /// Without any sign of life from the server.
    timeout_ms: u32 = 60_000,
    /// In all, whatever progress it reports.
    max_ms: u32 = 10 * 60_000,
    cancel: ?*const net.Cancel = null,
    progress: ?Progress = null,
};

pub const Reply = struct {
    ok: bool,
    /// Text for the model; good until the next request.
    text: []const u8,
    /// Something was left out or cut.
    complete: bool = true,
};

/// What the last list left out, for the server's page.
pub const Listed = struct { count: usize = 0, left_out: usize = 0, reason: []const u8 = "" };

const max_arguments = 1 << 20;
const max_junk = 100;
const max_notes = 20_000;

/// One server's connection, for one thread at a time. `max_message` bounds
/// one message of the server; storage is about twice that plus 2 MB.
pub fn Client(comptime max_message: usize) type {
    return struct {
        const Self = @This();

        config: Config = undefined,
        connected: bool = false,
        era: enum { modern, legacy } = .modern,
        version: [16]u8 = undefined,
        version_len: usize = 0,
        /// What the server offers, from its own words.
        offers: struct { tools: bool = false, resources: bool = false, prompts: bool = false } = .{},
        /// Set by the server's notifications; the app lists again and clears.
        tools_changed: std.atomic.Value(bool) = .init(false),
        resources_changed: std.atomic.Value(bool) = .init(false),
        prompts_changed: std.atomic.Value(bool) = .init(false),

        failures: u8 = 0,
        retry_at_ms: u64 = 0,
        problem_buf: [600]u8 = undefined,
        /// The server's own error text, cleaned.
        problem: []const u8 = "",
        error_code: i64 = 0,

        child: child_mod.Child = .{},
        exchange: http_stream.Exchange = .{},
        session: [256]u8 = undefined,
        session_len: usize = 0,
        next_id: u64 = 1,
        listen_id: u64 = 0,

        // The request being waited for.
        want: u64 = 0,
        answered: enum { no, result, failed } = .no,
        progress: ?Progress = null,
        heard_ms: u64 = 0,
        notes: usize = 0,
        junk: usize = 0,
        fault: ?Error = null,
        head_status: u16 = 0,
        head_sse: bool = false,

        /// Bytes from the server: `line[taken..have]`.
        line: services.big.Big([max_message]u8) = .{},
        have: usize = 0,
        taken: usize = 0,
        /// The message in canonical form; results point into it.
        message: services.big.Big([max_message]u8) = .{},
        value: []const u8 = "",
        request_buf: [max_arguments + (64 << 10)]u8 = undefined,
        out: services.big.Big([512 << 10]u8) = .{},
        out_len: usize = 0,
        out_whole: bool = true,
        /// An interface that came with the answer: its page as a raw JSON
        /// string, good until the next request.
        view: []const u8 = "",
        /// The last of what a local server wrote to its error output.
        log: [4096]u8 = undefined,
        log_len: usize = 0,

        pub fn init(self: *Self, config: Config) void {
            self.close();
            self.config = config;
            self.failures = 0;
            self.retry_at_ms = 0;
        }

        pub fn close(self: *Self) void {
            // A server is asked to end by closing its input, then ended.
            if (self.child.process != null) {
                self.child.closeInput();
                _ = self.child.waitExit(500);
            }
            self.child.close();
            self.connected = false;
            self.session_len = 0;
            self.listen_id = 0;
            self.have = 0;
            self.taken = 0;
        }

        /// Start or reach the server if that has not happened yet.
        pub fn connect(self: *Self, opts: Options) Error!void {
            if (self.connected) {
                if (self.config.transport != .stdio or self.child.exitCode() == null) return;
                self.close();
            }
            if (sys.monotonicMs() < self.retry_at_ms) return error.Waiting;
            self.handshake(opts) catch |err| {
                self.close();
                if (err != error.Cancelled) self.failed();
                return err;
            };
            self.connected = true;
            self.failures = 0;
            self.tools_changed.store(true, .release);
            if (self.config.transport == .stdio and self.era == .modern) self.listenHere(opts) catch {};
        }

        fn failed(self: *Self) void {
            self.failures +|= 1;
            self.retry_at_ms = sys.monotonicMs() + (@as(u64, 1000) << @intCast(@min(self.failures - 1, 6)));
        }

        fn handshake(self: *Self, opts: Options) Error!void {
            try self.open();
            self.offers = .{};
            self.setVersion(modern);
            self.era = .modern;
            var probe = opts;
            probe.timeout_ms = @min(opts.timeout_ms, 10_000);
            probe.progress = null;
            if (self.request("server/discover", "", "", "", probe)) {
                const chosen = self.choose(json.get(self.value, "supportedVersions") orelse "[]") orelse return error.Version;
                if (std.mem.eql(u8, chosen, modern)) {
                    self.readOffers();
                    return;
                }
            } else |err| switch (err) {
                error.Refused => if (self.error_code == -32022) {
                    // Knows this way of talking, but only other versions.
                    const data = json.get(self.value, "data") orelse "{}";
                    const chosen = self.choose(json.get(data, "supported") orelse "[]") orelse return error.Version;
                    if (std.mem.eql(u8, chosen, modern)) return error.BadMessage;
                } else if (self.error_code == -32021) return error.NotSupported,
                error.Timeout, error.BadMessage => {},
                // Some old servers end at the first message they do not know.
                error.Closed => {},
                else => return err,
            }
            if (self.config.transport == .stdio and self.child.exitCode() != null) try self.open();
            self.era = .legacy;
            self.setVersion(legacy_versions[0]);
            self.session_len = 0;
            try self.request("initialize", "\"protocolVersion\":\"" ++ legacy_versions[0] ++ "\",\"capabilities\":{\"extensions\":{\"io.modelcontextprotocol/ui\":{\"mimeTypes\":[\"text/html;profile=mcp-app\"]}}},\"clientInfo\":" ++ client_info, "", "", opts);
            var buf: [32]u8 = undefined;
            const theirs = shortString(self.value, "protocolVersion", &buf) orelse return error.BadMessage;
            for (legacy_versions) |v| {
                if (std.mem.eql(u8, v, theirs)) break;
            } else return error.Version;
            self.setVersion(theirs);
            self.readOffers();
            try self.notify("notifications/initialized", "", opts);
        }

        fn open(self: *Self) Error!void {
            switch (self.config.transport) {
                .http => {},
                .stdio => |s| {
                    self.close();
                    self.log_len = 0;
                    var base: child_mod.Base = .{};
                    var vars: [64]child_mod.Var = undefined;
                    var n = base.fill(&vars);
                    for (s.environment) |v| {
                        if (n == vars.len) return error.StartFailed;
                        for (vars[0..n]) |*old| {
                            if (!text.eqlFold(old.name, v.name)) continue;
                            old.value = v.value;
                            break;
                        } else {
                            vars[n] = v;
                            n += 1;
                        }
                    }
                    self.child.start(.{ .program = s.program, .args = s.args, .directory = s.directory, .environment = vars[0..n] }) catch |err| return if (err == error.NotFound) error.NotFound else error.StartFailed;
                },
            }
        }

        fn setVersion(self: *Self, v: []const u8) void {
            @memcpy(self.version[0..v.len], v);
            self.version_len = v.len;
        }
        pub fn versionText(self: *const Self) []const u8 {
            return self.version[0..self.version_len];
        }
        fn choose(_: *Self, list: []const u8) ?[]const u8 {
            for ([_][]const u8{modern} ++ legacy_versions) |mine| {
                var it: json.Items = .init(list);
                while (it.next()) |raw| if (raw.len == mine.len + 2 and std.mem.eql(u8, raw[1 .. raw.len - 1], mine)) return mine;
            }
            return null;
        }
        fn readOffers(self: *Self) void {
            const c = json.get(self.value, "capabilities") orelse "{}";
            self.offers = .{ .tools = json.get(c, "tools") != null, .resources = json.get(c, "resources") != null, .prompts = json.get(c, "prompts") != null };
        }

        // ── Lists ──

        /// Put the server's tools into the registry, under names of their
        /// own. Call `registry.dropServers` first when lists are renewed.
        pub fn addTools(self: *Self, tools: anytype, opts: Options) Error!Listed {
            try self.connect(opts);
            self.tools_changed.store(false, .release);
            if (!self.offers.tools) return .{};
            const Add = struct {
                client: *Self,
                tools: @TypeOf(tools),
                listed: Listed = .{},
                fn item(ctx: *@This(), raw: []const u8) void {
                    if (ctx.client.addTool(ctx.tools, raw)) |_| ctx.listed.count += 1 else |err| {
                        ctx.listed.left_out += 1;
                        ctx.listed.reason = switch (err) {
                            error.TooManyTools => "There are too many tools.",
                            error.TextFull => "The definitions of the tools are too long.",
                            error.BadHeader => "A tool asks for headers in a form the protocol forbids.",
                            else => "A tool's definition is not valid.",
                        };
                    }
                }
            };
            var add: Add = .{ .client = self, .tools = tools };
            try self.each("tools/list", "tools", &add, opts);
            return add.listed;
        }

        fn addTool(self: *Self, tools: anytype, raw: []const u8) !void {
            if (raw.len == 0 or raw[0] != '{') return error.BadSchema;
            var name: [256]u8 = undefined;
            const remote = shortString(raw, "name", &name) orelse return error.BadName;
            if (remote.len == 0 or remote.len > 128) return error.BadName;
            const schema = json.get(raw, "inputSchema") orelse return error.BadSchema;
            if (schema.len > 32 << 10) return error.BadSchema;
            if (self.config.transport == .http and self.era == .modern and !headersValid(schema)) return error.BadHeader;
            var local: [64]u8 = undefined;
            var title_raw: [1024]u8 = undefined;
            var title: [120]u8 = undefined;
            var words_raw: [8 << 10]u8 = undefined;
            var words: [2048]u8 = undefined;
            const hints = json.get(raw, "annotations") orelse "{}";
            var view_buf: [600]u8 = undefined;
            const meta = json.get(raw, "_meta") orelse "{}";
            const view = shortString(json.get(meta, "ui") orelse "{}", "resourceUri", &view_buf) orelse shortString(meta, "ui/resourceUri", &view_buf) orelse "";
            try tools.add(.{
                .name = localName(self.config.name, remote, &local),
                .title = json.plain(shortString(raw, "title", &title_raw) orelse remote, title.len, &title),
                .description = json.plain(shortString(raw, "description", &words_raw) orelse "", words.len, &words),
                .parameters = schema,
                .effects = .{ .external = true, .network = self.config.transport == .http },
                .server = self.config.id,
                .remote_name = remote,
                .view = if (std.mem.startsWith(u8, view, "ui://")) view else "",
                // "Only reads" is a claim and changes nothing.
                .destructive = json.getBool(hints, "destructiveHint") orelse false,
                .fingerprint = self.config.fingerprint(),
            });
        }

        /// Calls `sink.item(raw)` for each entry, over all pages.
        pub fn each(self: *Self, method: []const u8, key: []const u8, sink: anytype, opts: Options) Error!void {
            var cursor: [2048]u8 = undefined;
            var members: [2100]u8 = undefined;
            var len: usize = 0;
            var count: usize = 0;
            for (0..64) |_| {
                const m: []const u8 = if (len == 0) "" else std.fmt.bufPrint(&members, "\"cursor\":{s}", .{cursor[0..len]}) catch unreachable;
                try self.request(method, m, "", "", opts);
                var it: json.Items = .init(json.get(self.value, key) orelse return error.BadMessage);
                while (it.next()) |raw| {
                    if (count == 1000) return error.TooBig;
                    count += 1;
                    sink.item(raw);
                }
                const next = json.get(self.value, "nextCursor") orelse return;
                if (next[0] != '"') return;
                if (next.len > cursor.len) return error.TooBig;
                // The same page for ever.
                if (std.mem.eql(u8, next, cursor[0..len])) return error.BadMessage;
                @memcpy(cursor[0..next.len], next);
                len = next.len;
            }
            return error.TooBig;
        }

        /// Resources as text: address, name, kind.
        pub fn listResources(self: *Self, opts: Options) Error!Reply {
            try self.connect(opts);
            self.resources_changed.store(false, .release);
            return self.render("resources/list", "resources", &.{ "uri", "name", "mimeType", "description" }, self.offers.resources, opts);
        }
        pub fn listPrompts(self: *Self, opts: Options) Error!Reply {
            try self.connect(opts);
            self.prompts_changed.store(false, .release);
            return self.render("prompts/list", "prompts", &.{ "name", "title", "description", "arguments" }, self.offers.prompts, opts);
        }
        fn render(self: *Self, method: []const u8, key: []const u8, comptime fields: []const []const u8, offered: bool, opts: Options) Error!Reply {
            if (!offered) return error.NotSupported;
            self.clear();
            const Put = struct {
                client: *Self,
                fn item(ctx: *@This(), raw: []const u8) void {
                    if (raw[0] != '{') return;
                    inline for (fields, 0..) |f, i| if (json.get(raw, f)) |v| {
                        if (i > 0) ctx.client.put("  ");
                        if (v[0] == '"') ctx.client.putString(v) else ctx.client.put(v);
                    };
                    ctx.client.put("\n");
                }
            };
            var put_: Put = .{ .client = self };
            try self.each(method, key, &put_, opts);
            return .{ .ok = true, .text = self.out.get()[0..self.out_len], .complete = self.out_whole };
        }

        // ── Calls ──

        /// `arguments` are the canonical bytes the user allowed.
        pub fn callTool(self: *Self, tool: *const registry.Tool, arguments: []const u8, opts: Options) Error!Reply {
            if (tool.server != self.config.id or arguments.len > max_arguments) return error.NotSupported;
            try self.connect(opts);
            var name: [800]u8 = undefined;
            var members = json.Writer.init(&name);
            members.string(tool.remote_name);
            if (members.overflow) return error.NotSupported;
            var headers: [8 << 10]u8 = undefined;
            var extra: []const u8 = "";
            if (self.config.transport == .http and self.era == .modern) extra = parameterHeaders(tool.parameters, arguments, &headers) orelse return error.TooBig;
            self.clear();
            const parts = [_][]const u8{ "\"name\":", members.bytes(), ",\"arguments\":", arguments };
            try self.requestParts("tools/call", &parts, tool.remote_name, extra, opts);
            if (self.inputRequired()) return .{ .ok = false, .text = "The server asks for more input from the user in the middle of the call. That is not supported here.", .complete = false };
            var it: json.Items = .init(json.get(self.value, "content") orelse "[]");
            while (it.next()) |item| self.block(item);
            if (self.out_len == 0) if (json.get(self.value, "structuredContent")) |v| self.put(v);
            return .{ .ok = !(json.getBool(self.value, "isError") orelse false), .text = std.mem.trimEnd(u8, self.out.get()[0..self.out_len], "\n"), .complete = self.out_whole };
        }

        pub fn readResource(self: *Self, uri: []const u8, opts: Options) Error!Reply {
            try self.connect(opts);
            if (!self.offers.resources) return error.NotSupported;
            var buf: [8 << 10]u8 = undefined;
            var w = json.Writer.init(&buf);
            w.string(uri);
            if (w.overflow) return error.TooBig;
            self.clear();
            try self.requestParts("resources/read", &.{ "\"uri\":", w.bytes() }, uri, "", opts);
            if (self.inputRequired()) return error.NotSupported;
            var it: json.Items = .init(json.get(self.value, "contents") orelse return error.BadMessage);
            while (it.next()) |item| self.resource(item);
            return .{ .ok = true, .text = self.out.get()[0..self.out_len], .complete = self.out_whole };
        }

        /// The page of an interface as a raw JSON string; empty when there is
        /// none of a kind that can be shown. Good until the next request.
        pub fn readView(self: *Self, uri: []const u8, opts: Options) Error![]const u8 {
            _ = try self.readResource(uri, opts);
            return self.view;
        }

        /// `arguments`: a JSON object of strings. The result is what the
        /// server proposes to say, by role; the user sees it before use.
        pub fn getPrompt(self: *Self, name: []const u8, arguments: []const u8, opts: Options) Error!Reply {
            try self.connect(opts);
            if (!self.offers.prompts) return error.NotSupported;
            var buf: [2048]u8 = undefined;
            var w = json.Writer.init(&buf);
            w.string(name);
            if (w.overflow or arguments.len > max_arguments) return error.TooBig;
            self.clear();
            try self.requestParts("prompts/get", &.{ "\"name\":", w.bytes(), ",\"arguments\":", arguments }, name, "", opts);
            if (self.inputRequired()) return error.NotSupported;
            var it: json.Items = .init(json.get(self.value, "messages") orelse return error.BadMessage);
            while (it.next()) |m| {
                var role: [16]u8 = undefined;
                self.put(if (std.mem.eql(u8, shortString(m, "role", &role) orelse "", "assistant")) "[assistant]\n" else "[user]\n");
                if (json.get(m, "content")) |c| self.block(c);
            }
            return .{ .ok = true, .text = self.out.get()[0..self.out_len], .complete = self.out_whole };
        }

        fn inputRequired(self: *Self) bool {
            var kind: [32]u8 = undefined;
            return std.mem.eql(u8, shortString(self.value, "resultType", &kind) orelse "complete", "input_required");
        }

        fn block(self: *Self, item: []const u8) void {
            if (item.len == 0 or item[0] != '{') return;
            var kind_buf: [32]u8 = undefined;
            const kind = shortString(item, "type", &kind_buf) orelse return;
            if (std.mem.eql(u8, kind, "text")) {
                if (json.get(item, "text")) |t| self.putString(t);
            } else if (std.mem.eql(u8, kind, "resource")) {
                return self.resource(json.get(item, "resource") orelse return);
            } else if (std.mem.eql(u8, kind, "resource_link")) {
                self.put("[resource ");
                if (json.get(item, "uri")) |u| self.putString(u);
                self.put("]");
            } else {
                self.put(if (std.mem.eql(u8, kind, "image")) "[A picture, not shown]" else if (std.mem.eql(u8, kind, "audio")) "[A recording, not played]" else "[Content of an unknown kind]");
                self.out_whole = false;
            }
            self.put("\n");
        }
        fn resource(self: *Self, item: []const u8) void {
            if (item.len == 0 or item[0] != '{') return;
            var uri: [600]u8 = undefined;
            var mime: [100]u8 = undefined;
            if (std.mem.startsWith(u8, shortString(item, "uri", &uri) orelse "", "ui://") and std.mem.startsWith(u8, shortString(item, "mimeType", &mime) orelse "", "text/html")) if (json.get(item, "text")) |t| if (t[0] == '"') {
                self.view = t;
                return self.put("[An interactive view, shown to the user]\n");
            };
            if (json.get(item, "text")) |t| self.putString(t) else {
                self.put("[Binary content, not shown]");
                self.out_whole = false;
            }
            self.put("\n");
        }

        fn clear(self: *Self) void {
            self.out_len = 0;
            self.out_whole = true;
            self.view = "";
        }
        fn put(self: *Self, bytes: []const u8) void {
            const piece = text.utf8Prefix(bytes, self.out.get().len - self.out_len);
            if (piece.len < bytes.len) self.out_whole = false;
            @memcpy(self.out.get()[self.out_len..][0..piece.len], piece);
            self.out_len += piece.len;
        }
        /// A JSON string's text without invisible characters. `request_buf`
        /// is free once the answer is here.
        fn putString(self: *Self, raw: []const u8) void {
            var cut = raw;
            if (raw.len > self.request_buf.len) {
                // Safe to cut only where no escape begins.
                var n = self.request_buf.len - 16;
                while (n > 1 and (raw[n - 1] == '\\' or std.mem.findScalar(u8, raw[n - 8 .. n], '\\') != null or raw[n] & 0xC0 == 0x80)) n -= 1;
                cut = raw[0..n];
                self.out_whole = false;
            }
            const inner = if (cut.len == raw.len) raw[1 .. raw.len - 1] else cut[1..];
            const value = @import("json_pull").unescape(inner, &self.request_buf) orelse return;
            const room = self.out.get()[self.out_len..];
            const clean = json.plain(value, room.len, room);
            if (clean.len + 3 >= room.len) self.out_whole = false;
            self.out_len += clean.len;
        }

        // ── Requests ──

        pub fn request(self: *Self, method: []const u8, members: []const u8, name: []const u8, headers: []const u8, opts: Options) Error!void {
            const one = [_][]const u8{members};
            return self.requestParts(method, one[0..@intFromBool(members.len > 0)], name, headers, opts);
        }

        /// Send and wait. The result object is in `value`.
        fn requestParts(self: *Self, method: []const u8, members: []const []const u8, name: []const u8, headers: []const u8, opts: Options) Error!void {
            const id = self.next_id;
            self.next_id += 1;
            const body = try self.write(id, method, members, opts.progress != null);
            self.want = id;
            self.answered = .no;
            self.progress = opts.progress;
            self.problem = "";
            self.error_code = 0;
            self.notes = 0;
            self.fault = null;
            self.value = "{}";
            const result = switch (self.config.transport) {
                .stdio => self.overPipes(id, method, body, opts),
                .http => self.overHttp(body, method, name, headers, opts),
            };
            self.want = 0;
            self.progress = null;
            result catch |err| {
                switch (err) {
                    // After these nobody knows where in the stream we are.
                    error.Closed, error.BadMessage, error.TooBig => if (self.connected) {
                        self.close();
                        self.failed();
                    },
                    else => {},
                }
                return err;
            };
            if (self.answered == .failed) return error.Refused;
        }

        fn write(self: *Self, id: ?u64, method: []const u8, members: []const []const u8, progress: bool) Error![]const u8 {
            var w: std.Io.Writer = .fixed(&self.request_buf);
            self.writeTo(&w, id, method, members, progress) catch return error.TooBig;
            return w.buffered();
        }
        fn writeTo(self: *Self, w: *std.Io.Writer, id: ?u64, method: []const u8, members: []const []const u8, progress: bool) !void {
            try w.writeAll("{\"jsonrpc\":\"2.0\"");
            if (id) |n| try w.print(",\"id\":{d}", .{n});
            try w.print(",\"method\":\"{s}\",\"params\":{{", .{method});
            for (members) |m| try w.writeAll(m);
            const meta = self.era == .modern or progress;
            if (meta) {
                if (members.len > 0) try w.writeAll(",");
                try w.writeAll("\"_meta\":{");
                if (progress) try w.print("\"progressToken\":{d}{s}", .{ id.?, if (self.era == .modern) "," else "" });
                if (self.era == .modern) try w.writeAll("\"io.modelcontextprotocol/protocolVersion\":\"" ++ modern ++ "\",\"io.modelcontextprotocol/clientInfo\":" ++ client_info ++ ",\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/ui\":{\"mimeTypes\":[\"text/html;profile=mcp-app\"]}}}");
                try w.writeAll("}");
            }
            try w.writeAll("}}");
        }

        fn notify(self: *Self, method: []const u8, members: []const u8, opts: Options) Error!void {
            const one = [_][]const u8{members};
            const body = try self.write(null, method, one[0..@intFromBool(members.len > 0)], false);
            switch (self.config.transport) {
                .stdio => try self.send(body, sys.monotonicMs() + @min(opts.timeout_ms, 5000), opts.cancel),
                .http => {
                    self.answered = .no;
                    self.fault = null;
                    self.post(body, method, "", "", opts) catch |err| if (err != error.Closed) return err;
                },
            }
        }

        // ── Pipes ──

        fn overPipes(self: *Self, id: u64, method: []const u8, body: []const u8, opts: Options) Error!void {
            const limit = sys.monotonicMs() + opts.max_ms;
            self.heard_ms = sys.monotonicMs();
            self.send(body, self.heard_ms + opts.timeout_ms, opts.cancel) catch |err| {
                // Half a message may be in the pipe: only a new start helps.
                self.close();
                return err;
            };
            self.wait(limit, opts) catch |err| {
                if ((err == error.Cancelled or err == error.Timeout) and !std.mem.eql(u8, method, "initialize")) {
                    var buf: [100]u8 = undefined;
                    self.sendCancelled(std.fmt.bufPrint(&buf, "\"requestId\":{d},\"reason\":\"{s}\"", .{ id, if (err == error.Timeout) "timeout" else "stopped by the user" }) catch unreachable);
                }
                return err;
            };
        }
        fn sendCancelled(self: *Self, members: []const u8) void {
            const body = self.write(null, "notifications/cancelled", &.{members}, false) catch return;
            self.send(body, sys.monotonicMs() + 1000, null) catch self.close();
        }

        fn wait(self: *Self, limit: u64, opts: Options) Error!void {
            while (true) {
                if (try self.pump()) {
                    if (self.fault) |f| return f;
                    if (self.answered != .no) return;
                    if (self.notes > max_notes) return error.BadMessage;
                    // A server that never stops talking must not keep this
                    // from looking at the clock.
                } else child_mod.sleepMs(2);
                if (opts.cancel) |c| if (c.requested()) return error.Cancelled;
                const now = sys.monotonicMs();
                if (now >= limit or now >= self.heard_ms + opts.timeout_ms) return error.Timeout;
            }
        }

        /// Look for notifications while nothing is asked, now and then.
        pub fn poll(self: *Self) void {
            if (!self.connected or self.config.transport != .stdio) return;
            for (0..200) |_| if (!(self.pump() catch {
                self.close();
                self.failed();
                self.tools_changed.store(true, .release);
                return;
            })) return;
        }

        /// Handle one line if there is one.
        fn pump(self: *Self) Error!bool {
            self.drainErrors();
            if (std.mem.findScalar(u8, self.line.get()[self.taken..self.have], '\n')) |n| {
                const at = self.taken;
                self.taken += n + 1;
                const raw = std.mem.trim(u8, self.line.get()[at..][0..n], " \t\r");
                if (raw.len > 0) self.dispatch(raw);
                return true;
            }
            if (self.taken > 0) {
                std.mem.copyForwards(u8, self.line.get()[0 .. self.have - self.taken], self.line.get()[self.taken..self.have]);
                self.have -= self.taken;
                self.taken = 0;
            }
            return self.fill();
        }
        fn fill(self: *Self) Error!bool {
            if (self.have == self.line.get().len) return error.TooBig;
            const n = self.child.read(.output, self.line.get()[self.have..]) catch return error.Closed;
            self.have += n;
            return n > 0;
        }
        fn drainErrors(self: *Self) void {
            var buf: [2048]u8 = undefined;
            for (0..16) |_| {
                const n = self.child.read(.errors, &buf) catch return;
                if (n == 0) return;
                const keep = @min(self.log_len, self.log.len - n);
                std.mem.copyForwards(u8, self.log[0..keep], self.log[self.log_len - keep .. self.log_len]);
                @memcpy(self.log[keep..][0..n], buf[0..n]);
                self.log_len = keep + n;
            }
        }
        /// What a local server last wrote to its error output, cleaned.
        pub fn logText(self: *const Self, out: []u8) []const u8 {
            return json.plain(self.log[0..self.log_len], out.len, out);
        }

        fn send(self: *Self, body: []const u8, until: u64, cancel: ?*const net.Cancel) Error!void {
            for ([_][]const u8{ body, "\n" }) |part| {
                var at: usize = 0;
                while (at < part.len) {
                    const n = self.child.write(part[at..]) catch return error.Closed;
                    at += n;
                    if (n > 0) continue;
                    // It may be waiting for us to read.
                    self.drainErrors();
                    if (self.have < self.line.get().len) _ = try self.fill();
                    if (cancel) |c| if (c.requested()) return error.Cancelled;
                    if (sys.monotonicMs() >= until) return error.Timeout;
                    child_mod.sleepMs(1);
                }
            }
        }

        fn listenHere(self: *Self, opts: Options) Error!void {
            const id = self.next_id;
            self.next_id += 1;
            const body = try self.write(id, "subscriptions/listen", &.{listen_filter}, false);
            self.send(body, sys.monotonicMs() + @min(opts.timeout_ms, 5000), opts.cancel) catch |err| {
                self.close();
                return err;
            };
            self.listen_id = id;
        }

        // ── HTTP ──

        fn overHttp(self: *Self, body: []const u8, method: []const u8, name: []const u8, headers: []const u8, opts: Options) Error!void {
            const session = self.session_len > 0;
            self.post(body, method, name, headers, opts) catch |err| {
                if (err == error.Cancelled and self.era == .legacy and self.connected) {
                    // There, closing the stream alone does not cancel.
                    var buf: [80]u8 = undefined;
                    const m = std.fmt.bufPrint(&buf, "\"requestId\":{d}", .{self.want}) catch unreachable;
                    self.notify("notifications/cancelled", m, .{ .timeout_ms = 2000, .max_ms = 2000 }) catch {};
                    return error.Cancelled;
                }
                return err;
            };
            if (self.fault) |f| return f;
            if (self.answered != .no) {
                if (self.answered == .result and self.head_status >= 300) return error.BadMessage;
                return;
            }
            return switch (self.head_status) {
                401, 403 => error.NeedsSignIn,
                404 => if (session) gone: {
                    // The session ended before the server looked at this.
                    self.close();
                    break :gone error.Closed;
                } else error.NotFound,
                200...299 => error.Closed,
                // Also what an old server says to a request it cannot place.
                400, 405, 406, 415 => error.BadMessage,
                else => error.ConnectFailed,
            };
        }

        fn post(self: *Self, body: []const u8, method: []const u8, name: []const u8, headers: []const u8, opts: Options) Error!void {
            const http = self.config.transport.http;
            var buf: [20 << 10]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            self.writeHeaders(&w, method, name, headers) catch return error.TooBig;
            var sse: http_stream.SseParser = .{ .buf = self.line.get() };
            var sink: HttpSink = .{ .client = self, .sse = &sse };
            self.have = 0;
            self.head_status = 0;
            _ = self.exchange.run(.{
                .method = .POST,
                .url = http.url,
                .headers = w.buffered(),
                .bearer = if (http.token) |t| t.reveal() else "",
                .content_type = "application/json",
                .body = body,
                .connect_ms = @min(opts.timeout_ms, 15_000),
                .idle_ms = opts.timeout_ms,
                .total_ms = opts.max_ms,
                .max_redirects = 0,
                .cancel = opts.cancel,
                .roots_fn = self.config.roots_fn,
            }, .{ .ctx = &sink, .on_head = HttpSink.onHead, .on_data = HttpSink.onData }) catch |err| switch (err) {
                // Our own stop, when the answer has come.
                error.Stopped => return if (self.answered != .no or self.fault != null) {} else error.BadMessage,
                error.Cancelled => return error.Cancelled,
                error.Timeout => return error.Timeout,
                error.DnsFailed => return error.NotFound,
                error.ConnectFailed, error.TlsFailed, error.CertificateInvalid, error.TooManyRedirects => return error.ConnectFailed,
                error.InsecureUrl, error.InvalidUrl => return error.InsecureUrl,
                error.InvalidHeader => return error.NeedsSignIn,
                error.BadResponse, error.UnsupportedEncoding => return error.BadMessage,
                error.HeadTooLarge, error.BodyTooLarge => return error.TooBig,
                error.SendFailed, error.RecvFailed, error.Truncated => return error.Closed,
            };
            if (!self.head_sse and self.have > 0) {
                // Error pages in HTML are no answer; the status speaks.
                const first = std.mem.trimStart(u8, self.line.get()[0..self.have], " \t\r\n");
                if (first.len > 0 and first[0] == '{') self.dispatch(first) else if (self.head_status < 300) return error.BadMessage;
            }
        }

        fn writeHeaders(self: *Self, w: *std.Io.Writer, method: []const u8, name: []const u8, headers: []const u8) !void {
            try w.writeAll("Accept: application/json, text/event-stream\r\n");
            for (self.config.transport.http.headers) |v| if (validHeader(v.name, v.value)) try w.print("{s}: {s}\r\n", .{ v.name, v.value });
            if (!std.mem.eql(u8, method, "initialize")) try w.print("MCP-Protocol-Version: {s}\r\n", .{self.versionText()});
            if (self.era == .modern) {
                try w.print("Mcp-Method: {s}\r\n", .{method});
                if (name.len > 0) {
                    try w.writeAll("Mcp-Name: ");
                    try headerValue(w, name);
                }
                try w.writeAll(headers);
            } else if (self.session_len > 0) try w.print("MCP-Session-Id: {s}\r\n", .{self.session[0..self.session_len]});
        }

        const HttpSink = struct {
            client: *Self,
            sse: *http_stream.SseParser,

            fn onHead(ctx: *anyopaque, head: *const @import("zpm_http").Response) bool {
                const self: *HttpSink = @ptrCast(@alignCast(ctx));
                const c = self.client;
                c.head_status = head.status;
                c.head_sse = head.status < 300 and text.findFold(head.header("content-type") orelse "", "text/event-stream") != null;
                if (c.era == .legacy) if (head.header("mcp-session-id")) |id| {
                    // Goes back to the server as a header: visible ASCII only.
                    if (id.len > c.session.len) return false;
                    for (id) |b| if (b < 0x21 or b > 0x7e) return false;
                    @memcpy(c.session[0..id.len], id);
                    c.session_len = id.len;
                };
                return true;
            }
            fn onData(ctx: *anyopaque, bytes: []const u8) bool {
                const self: *HttpSink = @ptrCast(@alignCast(ctx));
                const c = self.client;
                if (c.head_sse) {
                    self.sse.feed(bytes, .{ .ctx = c, .on_event = onEvent }) catch |err| {
                        if (err == error.EventTooLarge) c.fault = error.TooBig;
                        return false;
                    };
                    return true;
                }
                if (bytes.len > c.line.get().len - c.have) {
                    c.fault = error.TooBig;
                    return false;
                }
                @memcpy(c.line.get()[c.have..][0..bytes.len], bytes);
                c.have += bytes.len;
                return true;
            }
            fn onEvent(ctx: *anyopaque, event: http_stream.SseEvent) bool {
                const c: *Self = @ptrCast(@alignCast(ctx));
                if (event.data.len == 0) return true;
                c.dispatch(event.data);
                if (c.notes > max_notes) c.fault = error.BadMessage;
                return c.answered == .no and c.fault == null;
            }
        };

        // ── Messages ──

        fn dispatch(self: *Self, raw: []const u8) void {
            // After the answer `message` is in use.
            if (self.answered != .no and self.want != 0) return;
            const m = json.canonicalObject(raw, self.message.get()) catch {
                // Many servers print other things too, by mistake.
                self.junk += 1;
                if (self.junk > max_junk) self.fault = error.BadMessage;
                return;
            };
            self.notes += 1;
            const id = json.get(m, "id");
            if (json.get(m, "method")) |method_raw| {
                var buf: [100]u8 = undefined;
                const method = if (method_raw.len <= buf.len) json.string(method_raw, &buf) orelse return else return;
                if (id) |i| return self.refuse(i, method);
                return self.noted(method, json.get(m, "params") orelse "{}");
            }
            var digits: [24]u8 = undefined;
            const mine = std.fmt.bufPrint(&digits, "{d}", .{self.want}) catch unreachable;
            const theirs = id orelse {
                // An error about a request it could not read.
                if (self.want != 0 and self.config.transport == .http) if (json.get(m, "error")) |e| self.refused(e);
                return;
            };
            // Late answers to requests given up, or invented ones.
            if (self.want == 0 or !std.mem.eql(u8, theirs, mine)) return;
            if (json.get(m, "error")) |e| return self.refused(e);
            const result = json.get(m, "result") orelse "";
            if (result.len == 0 or result[0] != '{') {
                self.fault = error.BadMessage;
                return;
            }
            self.value = result;
            self.answered = .result;
        }

        fn refused(self: *Self, e: []const u8) void {
            self.answered = .failed;
            if (e.len == 0 or e[0] != '{') return;
            self.value = e;
            self.error_code = json.getInt(e, "code") orelse 0;
            var buf: [2400]u8 = undefined;
            self.problem = json.plain(shortString(e, "message", &buf) orelse "", self.problem_buf.len, &self.problem_buf);
        }

        /// A request of the server's. It may only ask whether we are alive.
        fn refuse(self: *Self, id: []const u8, method: []const u8) void {
            if (self.config.transport != .stdio or id.len > 200) return;
            var buf: [400]u8 = undefined;
            const reply = if (std.mem.eql(u8, method, "ping"))
                std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id})
            else
                std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id});
            self.send(reply catch return, sys.monotonicMs() + 1000, null) catch {
                self.fault = error.Closed;
            };
        }

        fn noted(self: *Self, method: []const u8, params: []const u8) void {
            if (params.len == 0 or params[0] != '{') return;
            if (std.mem.eql(u8, method, "notifications/progress")) {
                const token = json.getInt(params, "progressToken") orelse return;
                if (self.want == 0 or token != @as(i64, @intCast(self.want))) return;
                self.heard_ms = sys.monotonicMs();
                const p = self.progress orelse return;
                var raw: [1200]u8 = undefined;
                var clean: [300]u8 = undefined;
                p.report(p.ctx, number(params, "progress"), number(params, "total"), json.plain(shortString(params, "message", &raw) orelse "", clean.len, &clean));
                return;
            }
            if (self.era == .modern and self.config.transport == .stdio) {
                const meta = json.get(params, "_meta") orelse return;
                if (meta[0] != '{' or self.listen_id == 0 or json.getInt(meta, "io.modelcontextprotocol/subscriptionId") != @as(i64, @intCast(self.listen_id))) return;
            }
            self.changed(method);
        }
        fn changed(self: *Self, method: []const u8) void {
            if (std.mem.eql(u8, method, "notifications/tools/list_changed")) self.tools_changed.store(true, .release);
            if (std.mem.eql(u8, method, "notifications/resources/list_changed")) self.resources_changed.store(true, .release);
            if (std.mem.eql(u8, method, "notifications/prompts/list_changed")) self.prompts_changed.store(true, .release);
        }
    };
}

/// Keeps a stream open to an HTTP server for its "list changed" messages, on
/// a thread of its own. `run` handles one connection; the caller waits
/// `delay_ms` and calls again until it is cancelled.
pub fn Listener(comptime ClientType: type) type {
    return struct {
        const Self = @This();
        client: *ClientType = undefined,
        exchange: http_stream.Exchange = .{},
        event: [64 << 10]u8 = undefined,
        message: [64 << 10]u8 = undefined,
        parser: http_stream.SseParser = undefined,
        good: bool = false,
        delay_ms: u64 = 1000,

        pub const End = enum { again, not_offered, cancelled };

        /// Copies what it needs of the client's state first; the client must
        /// be connected and idle at that moment, and may be used after.
        pub fn prepare(self: *Self, client: *ClientType, headers: *[1024]u8, body: *[1024]u8) Error!struct { headers: []const u8, body: []const u8 } {
            self.client = client;
            if (!client.connected or client.config.transport != .http) return error.NotSupported;
            var h: std.Io.Writer = .fixed(headers);
            h.print("Accept: {s}text/event-stream\r\nMCP-Protocol-Version: {s}\r\n", .{ if (client.era == .modern) "application/json, " else "", client.versionText() }) catch return error.TooBig;
            if (client.era == .modern) h.writeAll("Mcp-Method: subscriptions/listen\r\n") catch return error.TooBig;
            if (client.session_len > 0) h.print("MCP-Session-Id: {s}\r\n", .{client.session[0..client.session_len]}) catch return error.TooBig;
            if (client.era == .legacy) return .{ .headers = h.buffered(), .body = "" };
            var b: std.Io.Writer = .fixed(body);
            client.writeTo(&b, 1 << 40, "subscriptions/listen", &.{listen_filter}, false) catch return error.TooBig;
            return .{ .headers = h.buffered(), .body = b.buffered() };
        }

        pub fn run(self: *Self, headers: []const u8, body: []const u8, cancel: *const net.Cancel) End {
            const c = self.client;
            const http = c.config.transport.http;
            self.parser = .{ .buf = &self.event };
            self.good = false;
            const result = self.exchange.run(.{
                .method = if (body.len > 0) .POST else .GET,
                .url = http.url,
                .headers = headers,
                .bearer = if (http.token) |t| t.reveal() else "",
                .content_type = if (body.len > 0) "application/json" else "",
                .body = body,
                // Quiet is normal here.
                .idle_ms = 0,
                .max_redirects = 0,
                .cancel = cancel,
                .roots_fn = c.config.roots_fn,
            }, .{ .ctx = self, .on_head = onHead, .on_data = onData });
            const status = if (result) |r| r.status else |err| status: {
                if (err == error.Cancelled) return .cancelled;
                break :status 0;
            };
            if (status >= 400 and status < 500) return .not_offered;
            self.delay_ms = if (self.good) std.math.clamp(self.parser.retry_ms orelse 1000, 250, 60_000) else @min(self.delay_ms * 2, 60_000);
            // Something may have changed while nobody listened.
            if (self.good) c.tools_changed.store(true, .release);
            return .again;
        }
        fn onHead(ctx: *anyopaque, head: *const @import("zpm_http").Response) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.good = head.status == 200 and text.findFold(head.header("content-type") orelse "", "text/event-stream") != null;
            return self.good or head.status >= 400;
        }
        fn onData(ctx: *anyopaque, bytes: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.good) return true;
            self.parser.feed(bytes, .{ .ctx = self, .on_event = onEvent }) catch return false;
            return true;
        }
        fn onEvent(ctx: *anyopaque, event: http_stream.SseEvent) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const m = json.canonicalObject(event.data, &self.message) catch return true;
            var buf: [100]u8 = undefined;
            const method = shortString(m, "method", &buf) orelse return true;
            if (json.get(m, "id") == null) self.client.changed(method);
            return true;
        }
    };
}

const client_info = "{\"name\":\"studio\",\"version\":\"1.0\"}";
const listen_filter = "\"notifications\":{\"toolsListChanged\":true,\"promptsListChanged\":true,\"resourcesListChanged\":true}";

fn number(object: []const u8, key: []const u8) f64 {
    const v = std.fmt.parseFloat(f64, json.get(object, key) orelse return 0) catch return 0;
    return if (std.math.isFinite(v)) v else 0;
}

/// A member's text if it is a string that fits, escapes included.
fn shortString(object: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    const raw = json.get(object, key) orelse return null;
    if (raw.len < 2 or raw.len > out.len) return null;
    return json.string(raw, out);
}

/// mcp__server__tool, 64 characters at most. When something had to be
/// changed or cut, a short hash keeps two names apart.
pub fn localName(server: []const u8, tool: []const u8, out: *[64]u8) []const u8 {
    var n: usize = 0;
    var changed = false;
    const prefix = "mcp__";
    @memcpy(out[0..prefix.len], prefix);
    n = prefix.len;
    for (server[0..@min(server.len, 20)]) |c| {
        out[n] = if (std.ascii.isAlphanumeric(c) or c == '-') std.ascii.toLower(c) else '-';
        n += 1;
    }
    @memcpy(out[n..][0..2], "__");
    n += 2;
    for (tool) |c| {
        if (n == out.len) {
            changed = true;
            break;
        }
        const good = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        changed = changed or !good;
        out[n] = if (good) c else '_';
        n += 1;
    }
    if (changed) {
        var hash: [9]u8 = undefined;
        const h = std.fmt.bufPrint(&hash, "_{x:0>8}", .{@as(u32, @truncate(std.hash.Wyhash.hash(0, tool)))}) catch unreachable;
        n = @min(n, out.len - h.len);
        @memcpy(out[n..][0..h.len], h);
        n += h.len;
    }
    return out[0..n];
}

// ── x-mcp-header ──

/// Every annotation is where and what the protocol permits.
pub fn headersValid(schema: []const u8) bool {
    var names: [32][]const u8 = undefined;
    var n: usize = 0;
    if (!collect(schema, &names, &n, 0)) return false;
    return std.mem.count(u8, schema, "\"x-mcp-header\":") == n;
}
fn collect(schema: []const u8, names: *[32][]const u8, n: *usize, depth: usize) bool {
    if (depth > 16) return false;
    var it: json.Members = .init(json.get(schema, "properties") orelse return true);
    while (it.next()) |m| {
        if (m.value[0] != '{') continue;
        if (json.get(m.value, "x-mcp-header")) |raw| {
            if (raw.len < 3 or raw[0] != '"' or n.* == names.len) return false;
            const name = raw[1 .. raw.len - 1];
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
            for (names[0..n.*]) |old| if (text.eqlFold(old, name)) return false;
            const kind = json.get(m.value, "type") orelse return false;
            if (!std.mem.eql(u8, kind, "\"string\"") and !std.mem.eql(u8, kind, "\"integer\"") and !std.mem.eql(u8, kind, "\"boolean\"")) return false;
            names[n.*] = name;
            n.* += 1;
        }
        if (!collect(m.value, names, n, depth + 1)) return false;
    }
    return true;
}

/// The Mcp-Param-* lines of a call; null when they do not fit.
pub fn parameterHeaders(schema: []const u8, arguments: []const u8, out: []u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    mirror(&w, schema, arguments, 0) catch return null;
    return w.buffered();
}
fn mirror(w: *std.Io.Writer, schema: []const u8, arguments: []const u8, depth: usize) !void {
    if (depth > 16 or arguments.len == 0 or arguments[0] != '{') return;
    var it: json.Members = .init(json.get(schema, "properties") orelse return);
    while (it.next()) |m| {
        if (m.value[0] != '{') continue;
        const value = json.get(arguments, m.key) orelse continue;
        if (json.get(m.value, "x-mcp-header")) |name| if (!std.mem.eql(u8, value, "null") and value[0] != '{' and value[0] != '[') {
            try w.print("Mcp-Param-{s}: ", .{name[1 .. name.len - 1]});
            var buf: [4096]u8 = undefined;
            if (value[0] == '"') {
                if (value.len > buf.len) return error.WriteFailed;
                try headerValue(w, json.string(value, &buf) orelse return error.WriteFailed);
            } else if (json.integer(value)) |v| {
                try w.print("{d}\r\n", .{v});
            } else try headerValue(w, value);
        };
        try mirror(w, m.value, value, depth + 1);
    }
}

/// A value and the line end; anything but plain ASCII goes as Base64.
fn headerValue(w: *std.Io.Writer, value: []const u8) !void {
    var safe = value.len > 0 and value[0] != ' ' and value[value.len - 1] != ' ' and !(std.mem.startsWith(u8, value, "=?base64?") and std.mem.endsWith(u8, value, "?="));
    for (value) |c| safe = safe and c >= 0x20 and c < 0x7f;
    if (safe) return w.print("{s}\r\n", .{value});
    var buf: [8 << 10]u8 = undefined;
    if (std.base64.standard.Encoder.calcSize(value.len) > buf.len) return error.WriteFailed;
    try w.print("=?base64?{s}?=\r\n", .{std.base64.standard.Encoder.encode(&buf, value)});
}
