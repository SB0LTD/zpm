//! Whether a tool call runs, asks or is refused. Every call goes through
//! `decide`, repaired and remembered ones too.
//!
//! The strictest answer wins, in this order: off or blocked, a sandbox that
//! is not proven, a call that must always be seen, a tool set to Ask, the
//! chat's level, and only then what the user allowed before. A remembered
//! approval lifts the level's question and nothing else.
//!
//! Only `Actor.owner`, the person at this computer, can change a rule or
//! answer a question. There is no path from a tool's output, a server or the
//! model to any of these functions; API keys are refused here as well.
const std = @import("std");
const registry = @import("registry.sig");
const risk = @import("risk.sig");
const services = @import("studio_services");

const Tool = registry.Tool;
const text = services.text;

pub const Level = enum(u8) {
    /// Everything that touches files, code or a network asks.
    ask,
    /// Reading granted folders runs; writing, code, network and MCP ask.
    ask_before_changes,
    /// Granted folders, sandboxed code, network and MCP run; risky calls ask.
    automatic,
    /// No questions, except those that are always asked. The sandbox stays.
    full,

    pub const default: Level = .ask_before_changes;
    pub fn explain(self: Level) []const u8 {
        return switch (self) {
            .ask => "Every tool call waits for your answer.",
            .ask_before_changes => "Reading in folders you shared runs. Writing, code, web and connected servers ask first.",
            .automatic => "Tools run without asking. Risky ones still ask. Connected servers are outside the sandbox.",
            .full => "Nothing asks except sending pictures. Tools can change files in shared folders and use the internet. Code stays in the sandbox.",
        };
    }
    /// Unknown values from storage fall back to the strictest.
    pub fn parse(name: []const u8) Level {
        return std.meta.stringToEnum(Level, name) orelse .ask;
    }
};

pub const Rule = enum(u8) {
    /// Follow the level.
    default,
    allow,
    ask,
    off,
    pub fn parse(name: []const u8) Rule {
        return std.meta.stringToEnum(Rule, name) orelse .off;
    }
};

pub const Actor = enum { owner, managed, api_key, schedule, model };

/// Where the call wants to act, found from its arguments by the app.
pub const Target = struct {
    kind: enum { none, path, host, command } = .none,
    /// Real path, host name or command text (empty in a `Request`: the
    /// arguments are shown).
    value: []const u8 = "",
};

pub const Call = struct {
    chat: u64,
    tool: *const Tool,
    /// Canonical JSON; exactly these bytes are executed.
    arguments: []const u8,
    target: Target = .{},
    /// The path is in no granted folder, or in one granted for reading only.
    outside_grants: bool = false,
    /// Nobody is there to answer: a scheduled task, a chat run by API.
    unattended: bool = false,
    now_ms: i64,
};

pub const Why = enum {
    level,
    allowed_by_rule,
    allowed_before,
    harmless,
    tool_off,
    tools_paused,
    no_sandbox,
    outside_folders,
    sends_image,
    sends_for_good,
    tool_set_to_ask,
    marked_destructive,
    risky,
    screen_first,
    screen_program,
    screen_risky,
    screen_always,
    open_sandbox,
    nobody_to_ask,

    pub fn sentence(self: Why, r: risk.Risk) []const u8 {
        return switch (self) {
            .level => "Your permission level asks before this kind of call.",
            .allowed_by_rule => "This tool is set to Allow.",
            .allowed_before => "You allowed this before.",
            .harmless => "It only reads, or stays inside the studio.",
            .tool_off => "This tool is switched off.",
            .tools_paused => "Tools are paused.",
            .no_sandbox => "Code cannot run: the sandbox is not proven on this computer.",
            .outside_folders => "The place is not in a folder you shared for this.",
            .sends_image => "It would send a picture to someone else.",
            .sends_for_good => "It would send your work to another place. This is asked every time.",
            .tool_set_to_ask => "This tool is set to Ask.",
            .marked_destructive => "The tool can delete or change things for good.",
            .risky => r.reason(),
            .screen_first => "A model wants to see your screen and use your mouse and keyboard.",
            .screen_program => "It wants to use a program that you did not allow in this chat yet.",
            .screen_risky => "It wants to press keys that can close or delete something.",
            .screen_always => "It wants to use a terminal, a password manager or a tool of Windows. This is asked every time.",
            .open_sandbox => "The sandbox is set to Low: code can read your files and use the network.",
            .nobody_to_ask => "It needs an answer and nobody is there to give one.",
        };
    }
};

pub const Decision = struct {
    answer: enum { allow, ask, deny },
    why: Why,
    risk: risk.Risk = .none,

    pub fn sentence(self: Decision) []const u8 {
        return self.why.sentence(self.risk);
    }
};

/// How much a remembered approval covers. Always this tool as defined now,
/// always this chat.
pub const Scope = enum(u8) {
    once,
    /// The same arguments again.
    same_call,
    /// This folder and below.
    folder,
    /// This host, not its subdomains.
    host,
    /// Any call of the tool; risky ones still ask.
    tool,
};

pub const Error = error{ NotPermitted, TableFull, Gone, ScopeNotOffered, TooLarge };

pub const Config = struct {
    rules: usize = 256,
    grants: usize = 256,
    pending: usize = 8,
    /// Largest arguments that can wait for an answer.
    arguments: usize = 1 << 20,
    audit: usize = 512,
};

/// Not thread-safe: one owner, or a lock around it. With the default sizes
/// about 8.3 MB: static storage.
pub fn Policy(comptime config: Config) type {
    return struct {
        const Self = @This();
        const RuleEntry = struct { server: u32, name: [128]u8, name_len: u8, rule: Rule };
        const Grant = struct { chat: u64, tool: u64, scope: Scope, digest: [32]u8, target: [512]u8, target_len: u16 };
        const Pending = struct {
            state: enum { free, waiting, allowed, denied } = .free,
            request: Request = undefined,
            digest: [32]u8 = undefined,
            tool_name: [128]u8 = undefined,
            target: [1024]u8 = undefined,
            arguments: [config.arguments]u8 = undefined,
        };

        level: Level = .default,
        /// Chats with their own level; Full access is only given this way
        /// or by the owner for all.
        chat_levels: [64]struct { chat: u64 = 0, level: Level = .ask } = @splat(.{}),
        paused: bool = false,
        /// Set from sandbox.Status.proven(); false: code tools are refused.
        sandbox_proven: bool = false,
        /// The sandbox is on the level Low: each run of code asks.
        code_asks: bool = false,
        rules: [config.rules]RuleEntry = undefined,
        rule_len: usize = 0,
        grants: [config.grants]Grant = undefined,
        grant_len: usize = 0,
        pending: [config.pending]Pending = @splat(.{}),
        next_id: u64 = 1,
        audit: Audit(config.audit) = .{},

        // ── Settings: the owner only ──

        pub fn setLevel(self: *Self, actor: Actor, level: Level) Error!void {
            if (actor != .owner) return error.NotPermitted;
            self.level = level;
        }

        /// Null: follow the general level again. Choosing Ask also forgets
        /// what was allowed in this chat.
        pub fn setChatLevel(self: *Self, actor: Actor, chat: u64, level: ?Level) Error!void {
            if (actor != .owner) return error.NotPermitted;
            var free: ?usize = null;
            for (&self.chat_levels, 0..) |*slot, i| {
                if (slot.chat == chat) {
                    if (level) |l| slot.level = l else slot.chat = 0;
                    break;
                }
                if (slot.chat == 0 and free == null) free = i;
            } else if (level) |l| self.chat_levels[free orelse return error.TableFull] = .{ .chat = chat, .level = l };
            if (level == .ask) self.forgetChat(chat);
        }

        pub fn levelOf(self: *const Self, chat: u64) Level {
            for (self.chat_levels) |slot| if (chat != 0 and slot.chat == chat) return slot.level;
            return self.level;
        }

        pub fn setRule(self: *Self, actor: Actor, server: u32, name: []const u8, rule: Rule) Error!void {
            if (actor != .owner) return error.NotPermitted;
            if (name.len > 128) return error.TooLarge;
            const entry = for (self.rules[0..self.rule_len]) |*e| {
                if (e.server == server and std.mem.eql(u8, e.name[0..e.name_len], name)) break e;
            } else fresh: {
                if (self.rule_len == config.rules) return error.TableFull;
                self.rule_len += 1;
                break :fresh &self.rules[self.rule_len - 1];
            };
            entry.* = .{ .server = server, .name = undefined, .name_len = @intCast(name.len), .rule = rule };
            @memcpy(entry.name[0..name.len], name);
        }

        /// A rule for the tool; one with an empty name is for the whole
        /// server, and the stricter of the two counts.
        pub fn ruleOf(self: *const Self, tool: *const Tool) Rule {
            var own: Rule = .default;
            var server: Rule = .default;
            for (self.rules[0..self.rule_len]) |*e| {
                if (e.server != tool.server) continue;
                if (e.name_len == 0 and e.server != 0) server = e.rule;
                if (std.mem.eql(u8, e.name[0..e.name_len], tool.name)) own = e.rule;
            }
            if (own == .off or server == .off) return .off;
            if (own == .ask or server == .ask) return .ask;
            return if (own == .allow) .allow else server;
        }

        /// The server's address or command changed: Allow is no longer
        /// about the same thing. Off and Ask stay.
        pub fn serverChanged(self: *Self, server: u32) void {
            for (self.rules[0..self.rule_len]) |*e| if (e.server == server and e.rule == .allow) {
                e.rule = .default;
            };
        }

        pub fn offered(self: *const Self, tool: *const Tool) bool {
            if (self.paused or self.ruleOf(tool) == .off) return false;
            return !tool.effects.runs_code or self.sandbox_proven;
        }

        pub fn forgetChat(self: *Self, chat: u64) void {
            var n: usize = 0;
            for (self.grants[0..self.grant_len]) |g| if (g.chat != chat) {
                self.grants[n] = g;
                n += 1;
            };
            self.grant_len = n;
        }

        // ── Deciding ──

        pub fn decide(self: *const Self, call: Call) Decision {
            const d = self.weigh(call);
            if (d.answer == .ask and call.unattended) return .{ .answer = .deny, .why = .nobody_to_ask, .risk = d.risk };
            return d;
        }

        fn weigh(self: *const Self, call: Call) Decision {
            const tool = call.tool;
            const effects = tool.effects;
            const rule = self.ruleOf(tool);
            const level = self.levelOf(call.chat);
            const found = riskOf(call);
            if (self.paused) return .{ .answer = .deny, .why = .tools_paused };
            if (rule == .off) return .{ .answer = .deny, .why = .tool_off };
            if (effects.runs_code and !self.sandbox_proven) return .{ .answer = .deny, .why = .no_sandbox };
            // A question here cannot open the folder: the file tools would
            // refuse the path all the same. Sharing it is a separate step.
            if (call.outside_grants) return .{ .answer = .deny, .why = .outside_folders };
            if (effects.sends_image) return .{ .answer = .ask, .why = .sends_image };
            if (tool.always_ask) return .{ .answer = .ask, .why = .sends_for_good };
            if (tool.screen == .always) return .{ .answer = .ask, .why = .screen_always };
            if (rule == .ask) return .{ .answer = .ask, .why = .tool_set_to_ask, .risk = found };
            if (level != .full) {
                if (effects.runs_code and self.code_asks and !self.granted(call)) return .{ .answer = .ask, .why = .open_sandbox, .risk = found };
                if (found != .none) return .{ .answer = .ask, .why = .risky, .risk = found };
                if (tool.destructive) return .{ .answer = .ask, .why = .marked_destructive };
                switch (tool.screen) {
                    .no, .always => {},
                    // What it does here was allowed for the chat, program by program.
                    .free => if (level != .ask) return .{ .answer = .allow, .why = .allowed_before },
                    .first => return .{ .answer = .ask, .why = .screen_first },
                    .program => return .{ .answer = .ask, .why = .screen_program },
                    .risky => return .{ .answer = .ask, .why = .screen_risky },
                }
            }
            if (effects.none()) return .{ .answer = .allow, .why = .harmless };
            if (rule == .allow) return .{ .answer = .allow, .why = .allowed_by_rule };
            const runs = switch (level) {
                .ask => false,
                .ask_before_changes => effects.harmless(),
                .automatic, .full => true,
            };
            if (runs) return .{ .answer = .allow, .why = if (effects.harmless()) .harmless else .level };
            if (self.granted(call)) return .{ .answer = .allow, .why = .allowed_before };
            return .{ .answer = .ask, .why = .level };
        }

        fn granted(self: *const Self, call: Call) bool {
            const digest = digestOf(call);
            for (self.grants[0..self.grant_len]) |*g| {
                if (g.chat != call.chat or g.tool != call.tool.fingerprint) continue;
                const target = g.target[0..g.target_len];
                if (switch (g.scope) {
                    .once => false,
                    .same_call => std.mem.eql(u8, &g.digest, &digest),
                    .folder => call.target.kind == .path and below(call.target.value, target),
                    .host => call.target.kind == .host and text.eqlFold(call.target.value, target),
                    .tool => true,
                }) return true;
            }
            return false;
        }

        // ── Questions ──

        /// Put a call that must ask on the list. The arguments are copied:
        /// `take` hands out this copy, so nothing can change them between
        /// the card and the run.
        pub fn ask(self: *Self, call: Call, decision: Decision) Error!*const Request {
            if (call.arguments.len > config.arguments) return error.TooLarge;
            // A script is in the arguments already; the card shows those.
            const target: []const u8 = if (call.target.kind == .command) "" else call.target.value;
            if (target.len > 1024) return error.TooLarge;
            const slot = for (&self.pending) |*p| {
                if (p.state == .free) break p;
            } else return error.TableFull;
            @memcpy(slot.arguments[0..call.arguments.len], call.arguments);
            @memcpy(slot.tool_name[0..call.tool.name.len], call.tool.name);
            @memcpy(slot.target[0..target.len], target);
            slot.digest = digestOf(call);
            slot.state = .waiting;
            slot.request = .{
                .id = self.next_id,
                .chat = call.chat,
                .tool = slot.tool_name[0..call.tool.name.len],
                .fingerprint = call.tool.fingerprint,
                .effects = call.tool.effects,
                .arguments = slot.arguments[0..call.arguments.len],
                .target = .{ .kind = call.target.kind, .value = slot.target[0..target.len] },
                .decision = decision,
                .asked_ms = call.now_ms,
                .scopes = scopesFor(call, decision),
            };
            self.next_id += 1;
            return &slot.request;
        }

        pub fn waiting(self: *const Self, index: usize) ?*const Request {
            var n: usize = 0;
            for (&self.pending) |*p| if (p.state == .waiting) {
                if (n == index) return &p.request;
                n += 1;
            };
            return null;
        }

        /// The person's answer. error.Gone when the question was withdrawn
        /// or already answered: a late click does nothing.
        pub fn answer(self: *Self, actor: Actor, id: u64, allow: bool, scope: Scope) Error!void {
            if (actor != .owner) return error.NotPermitted;
            const slot = self.slotOf(id) orelse return error.Gone;
            if (slot.state != .waiting) return error.Gone;
            if (!allow) {
                slot.state = .denied;
                return;
            }
            if (!slot.request.scopes.contains(scope)) return error.ScopeNotOffered;
            if (scope != .once) {
                if (self.grant_len == config.grants) return error.TableFull;
                const target = switch (scope) {
                    .folder => services.sys.dirName(slot.request.target.value),
                    .host => slot.request.target.value,
                    else => "",
                };
                if (target.len > 512) return error.TooLarge;
                const g = &self.grants[self.grant_len];
                g.* = .{ .chat = slot.request.chat, .tool = slot.request.fingerprint, .scope = scope, .digest = slot.digest, .target = undefined, .target_len = @intCast(target.len) };
                @memcpy(g.target[0..target.len], target);
                self.grant_len += 1;
            }
            slot.state = .allowed;
        }

        pub const Taken = union(enum) { waiting, gone, denied, allowed: *const Request };

        /// What came of a question. An allowed one stays valid until `done`.
        pub fn take(self: *Self, id: u64) Taken {
            const slot = self.slotOf(id) orelse return .gone;
            switch (slot.state) {
                .waiting => return .waiting,
                .denied => {
                    slot.state = .free;
                    return .denied;
                },
                .allowed => return .{ .allowed = &slot.request },
                .free => return .gone,
            }
        }

        /// The call has run, or the reply was stopped.
        pub fn done(self: *Self, id: u64) void {
            if (self.slotOf(id)) |slot| slot.state = .free;
        }

        fn slotOf(self: *Self, id: u64) ?*Pending {
            for (&self.pending) |*p| if (p.state != .free and p.request.id == id) return p;
            return null;
        }
    };
}

/// Everything an approval card shows.
pub const Request = struct {
    id: u64,
    chat: u64,
    tool: []const u8,
    fingerprint: u64,
    effects: registry.Effects,
    /// Exactly what will run.
    arguments: []const u8,
    target: Target,
    decision: Decision,
    asked_ms: i64,
    /// The buttons that may be offered.
    scopes: std.EnumSet(Scope),
};

fn scopesFor(call: Call, decision: Decision) std.EnumSet(Scope) {
    var set: std.EnumSet(Scope) = .initOne(.once);
    if (decision.why == .open_sandbox and decision.risk == .none) set.insert(.same_call);
    // Only the level's own question can be answered for next time.
    if (decision.why != .level) return set;
    set.insert(.same_call);
    switch (call.target.kind) {
        // A folder worth remembering has something above it: never a drive.
        .path => if (std.mem.count(u8, services.sys.dirName(call.target.value), "\\") >= 1) set.insert(.folder),
        .host => set.insert(.host),
        .command, .none => set.insert(.tool),
    }
    return set;
}

fn riskOf(call: Call) risk.Risk {
    if (risk.unseen(call.target.value) or (call.target.kind != .none and risk.unseen(call.arguments))) return .disguised;
    if (call.tool.effects.network or call.tool.effects.external) {
        const sent = risk.ofSent(call.arguments, call.tool.effects.network and call.tool.server == 0);
        if (sent != .none) return sent;
    }
    return switch (call.target.kind) {
        .none, .host => .none,
        .path => if (call.tool.effects.writes) risk.ofWrite(call.target.value) else risk.ofPath(call.target.value),
        .command => risk.ofScript(if (std.mem.eql(u8, call.tool.name, "run_powershell")) .powershell else if (std.mem.eql(u8, call.tool.name, "run_python")) .python else .command, call.target.value),
    };
}

fn digestOf(call: Call) [32]u8 {
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(std.mem.asBytes(&call.tool.fingerprint));
    sha.update(call.arguments);
    // A relative path means another file when the folder changed.
    sha.update("\x00");
    sha.update(call.target.value);
    var out: [32]u8 = undefined;
    sha.final(&out);
    return out;
}

/// `path` is `folder` or below it. Both are real, absolute names.
fn below(path: []const u8, folder: []const u8) bool {
    if (folder.len == 0 or path.len < folder.len or !text.eqlFold(path[0..folder.len], folder)) return false;
    return path.len == folder.len or path[folder.len] == '\\';
}

// ── Audit ───────────────────────────────────────────────────────────────────

pub const Outcome = enum { decided, answered, ran, failed, stopped };

/// One line of the list. No arguments and no output: they may hold secrets.
/// The digest tells whether two entries are about the same call.
pub const Record = struct {
    at_ms: i64,
    chat: u64,
    tool: [64]u8,
    tool_len: u8,
    server: u32,
    answer: @FieldType(Decision, "answer"),
    why: Why,
    risk: risk.Risk,
    outcome: Outcome,
    /// The model wrote the call in a wrong form.
    repaired: bool,
    digest: [8]u8,

    pub fn toolName(self: *const Record) []const u8 {
        return self.tool[0..self.tool_len];
    }
    /// For a log file: one JSON object.
    pub fn write(self: *const Record, out: []u8) error{Full}![]const u8 {
        var w = @import("json.sig").Writer.init(out);
        w.beginObject();
        w.key("at");
        w.int(self.at_ms);
        w.key("chat");
        w.int(@bitCast(self.chat));
        w.field("tool", self.toolName());
        w.key("server");
        w.int(self.server);
        w.field("answer", @tagName(self.answer));
        w.field("why", @tagName(self.why));
        w.field("risk", @tagName(self.risk));
        w.field("outcome", @tagName(self.outcome));
        w.key("repaired");
        w.boolean(self.repaired);
        w.field("digest", &std.fmt.bytesToHex(self.digest, .lower));
        w.endObject();
        return if (w.overflow) error.Full else w.bytes();
    }
};

/// The newest records; `total` tells how many there ever were, so a writer
/// that saves them can see whether it missed any.
pub fn Audit(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        ring: [capacity]Record = undefined,
        total: u64 = 0,

        pub fn note(self: *Self, call: Call, decision: Decision, outcome: Outcome, repaired: bool) void {
            const r = &self.ring[@intCast(self.total % capacity)];
            const name = call.tool.name[0..@min(call.tool.name.len, 64)];
            r.* = .{
                .at_ms = call.now_ms,
                .chat = call.chat,
                .tool = undefined,
                .tool_len = @intCast(name.len),
                .server = call.tool.server,
                .answer = decision.answer,
                .why = decision.why,
                .risk = decision.risk,
                .outcome = outcome,
                .repaired = repaired,
                .digest = digestOf(call)[0..8].*,
            };
            @memcpy(r.tool[0..name.len], name);
            self.total += 1;
        }
        /// Record number `n` counted from 0; null when overwritten or not
        /// there yet.
        pub fn get(self: *const Self, n: u64) ?*const Record {
            if (n >= self.total or self.total - n > capacity) return null;
            return &self.ring[@intCast(n % capacity)];
        }
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const TestPolicy = Policy(.{ .rules = 8, .grants = 8, .pending = 2, .arguments = 256, .audit = 4 });

fn builtin(comptime name: []const u8) *const Tool {
    return comptime for (&registry.builtin_tools) |*t| {
        if (std.mem.eql(u8, t.name, name)) break t;
    } else unreachable;
}
const remote: Tool = .{ .name = "mcp__s__get", .server = 5, .remote_name = "get", .effects = .{ .external = true, .network = true }, .fingerprint = 1 };

fn callOf(t: *const Tool, args: []const u8, target: Target) Call {
    return .{ .chat = 1, .tool = t, .arguments = args, .target = target, .now_ms = 0 };
}

test "policy: writing, code and network ask by default" {
    var p: TestPolicy = .{ .sandbox_proven = true };
    try testing.expectEqual(.allow, p.decide(callOf(builtin("read_file"), "{}", .{ .kind = .path, .value = "C:\\w\\a.txt" })).answer);
    for ([_]*const Tool{ builtin("write_file"), builtin("edit_file"), builtin("run_python"), builtin("run_command"), builtin("fetch_page"), builtin("web_search"), builtin("remember"), &remote }) |t|
        try testing.expectEqual(.ask, p.decide(callOf(t, "{}", .{})).answer);
    try p.setLevel(.owner, .ask);
    try testing.expectEqual(.ask, p.decide(callOf(builtin("read_file"), "{}", .{})).answer);
    try p.setLevel(.owner, .automatic);
    try testing.expectEqual(.allow, p.decide(callOf(builtin("run_command"), "{}", .{ .kind = .command, .value = "dir" })).answer);
    try testing.expectEqual(Why.risky, p.decide(callOf(builtin("run_command"), "{}", .{ .kind = .command, .value = "del *" })).why);
    try testing.expectEqual(.ask, p.decide(callOf(builtin("read_file"), "{}", .{ .kind = .path, .value = "C:\\w\\.env" })).answer);
    try testing.expectEqual(Level.ask, Level.parse("everything"));
    try testing.expectEqual(Rule.off, Rule.parse("??"));
}

test "policy: code in the open sandbox asks each time, the same call only once" {
    var p: TestPolicy = .{ .level = .automatic, .sandbox_proven = true, .code_asks = true };
    const call = callOf(builtin("run_command"), "{\"command\":\"dir\"}", .{ .kind = .command, .value = "dir" });
    const d = p.decide(call);
    try testing.expectEqual(.ask, d.answer);
    try testing.expectEqual(Why.open_sandbox, d.why);
    try testing.expect(scopesFor(call, d).contains(.same_call) and !scopesFor(call, d).contains(.tool));
    try testing.expectEqual(.allow, p.decide(callOf(builtin("read_file"), "{}", .{ .kind = .path, .value = "C:\\w\\a.txt" })).answer);
    try p.setLevel(.owner, .full);
    try testing.expectEqual(.allow, p.decide(call).answer);
}

test "policy: refusing beats every permission" {
    var p: TestPolicy = .{ .level = .full };
    // Not even Full access runs code without a proven sandbox.
    try testing.expectEqual(Why.no_sandbox, p.decide(callOf(builtin("run_python"), "{}", .{})).why);
    try testing.expect(!p.offered(builtin("run_python")));
    p.sandbox_proven = true;
    try testing.expectEqual(.allow, p.decide(callOf(builtin("run_python"), "{}", .{})).answer);
    try p.setRule(.owner, 5, "mcp__s__get", .allow);
    try p.setRule(.owner, 5, "", .off);
    try testing.expectEqual(Why.tool_off, p.decide(callOf(&remote, "{}", .{})).why);
    try p.setRule(.owner, 5, "", .ask);
    try testing.expectEqual(.ask, p.decide(callOf(&remote, "{}", .{})).answer);
    try p.setRule(.owner, 5, "", .default);
    try testing.expectEqual(.allow, p.decide(callOf(&remote, "{}", .{})).answer);
    var c = callOf(builtin("write_file"), "{}", .{});
    c.outside_grants = true;
    try testing.expectEqual(.deny, p.decide(c).answer);
    var picture = remote;
    picture.effects.sends_image = true;
    try testing.expectEqual(.ask, p.decide(callOf(&picture, "{}", .{})).answer);
    p.paused = true;
    try testing.expectEqual(.deny, p.decide(callOf(builtin("read_file"), "{}", .{})).answer);
}

test "policy: only the owner changes or answers" {
    var p: TestPolicy = .{ .sandbox_proven = true };
    for ([_]Actor{ .managed, .api_key, .schedule, .model }) |actor| {
        try testing.expectError(error.NotPermitted, p.setLevel(actor, .full));
        try testing.expectError(error.NotPermitted, p.setChatLevel(actor, 1, .full));
        try testing.expectError(error.NotPermitted, p.setRule(actor, 0, "write_file", .allow));
        try testing.expectError(error.NotPermitted, p.answer(actor, 1, true, .once));
    }
    try p.setChatLevel(.owner, 7, .full);
    try testing.expectEqual(Level.full, p.levelOf(7));
    try testing.expectEqual(Level.default, p.levelOf(8));
    var c = callOf(builtin("write_file"), "{}", .{});
    c.unattended = true;
    try testing.expectEqual(Why.nobody_to_ask, p.decide(c).why);
}

test "policy: what was shown is what is handed out" {
    var p: TestPolicy = .{ .sandbox_proven = true };
    var args = "{\"command\":\"dir\"}".*;
    const c = callOf(builtin("run_command"), &args, .{ .kind = .command, .value = "dir" });
    const id = (try p.ask(c, p.decide(c))).id;
    try testing.expectEqualStrings("{\"command\":\"dir\"}", p.waiting(0).?.arguments);
    // The caller's buffer changes while the question is open.
    @memcpy(args[12..15], "del");
    try testing.expect(p.take(id) == .waiting);
    try p.answer(.owner, id, true, .once);
    try testing.expectEqualStrings("{\"command\":\"dir\"}", p.take(id).allowed.arguments);
    try testing.expectError(error.Gone, p.answer(.owner, id, true, .once));
    p.done(id);
    try testing.expect(p.take(id) == .gone);
    // Stopped while waiting: the late click has no effect.
    const other = (try p.ask(c, p.decide(c))).id;
    p.done(other);
    try testing.expectError(error.Gone, p.answer(.owner, other, true, .once));
    try testing.expect(p.take(other) == .gone);
    const third = (try p.ask(c, p.decide(c))).id;
    try p.answer(.owner, third, false, .once);
    try testing.expect(p.take(third) == .denied);
}

test "policy: remembered approvals are narrow" {
    var p: TestPolicy = .{ .sandbox_proven = true };
    const w = builtin("write_file");
    const c = callOf(w, "{\"path\":\"a\"}", .{ .kind = .path, .value = "C:\\work\\notes\\a.txt" });
    const q = try p.ask(c, p.decide(c));
    try testing.expect(!q.scopes.contains(.tool));
    try testing.expectError(error.ScopeNotOffered, p.answer(.owner, q.id, true, .tool));
    try p.answer(.owner, q.id, true, .folder);
    p.done(q.id);
    const at = struct {
        fn f(path: []const u8) Call {
            return callOf(builtin("write_file"), "{}", .{ .kind = .path, .value = path });
        }
    }.f;
    try testing.expectEqual(Why.allowed_before, p.decide(at("C:\\Work\\notes\\deep\\b.txt")).why);
    try testing.expectEqual(.ask, p.decide(at("C:\\work\\notes-2\\b.txt")).answer);
    try testing.expectEqual(.ask, p.decide(at("C:\\work\\b.txt")).answer);
    // Risky paths ask even inside an allowed folder; other chats ask.
    try testing.expectEqual(Why.risky, p.decide(at("C:\\work\\notes\\.env")).why);
    var elsewhere = at("C:\\work\\notes\\a.txt");
    elsewhere.chat = 2;
    try testing.expectEqual(.ask, p.decide(elsewhere).answer);
    // Choosing Ask again forgets it.
    try p.setChatLevel(.owner, 1, .ask);
    try p.setChatLevel(.owner, 1, null);
    try testing.expectEqual(.ask, p.decide(at("C:\\work\\notes\\a.txt")).answer);

    // A server that changes its tool after the approval asks again.
    const h = callOf(&remote, "{}", .{});
    const hq = try p.ask(h, p.decide(h));
    try p.answer(.owner, hq.id, true, .tool);
    p.done(hq.id);
    try testing.expectEqual(.allow, p.decide(h).answer);
    var changed = remote;
    changed.fingerprint = 2;
    try testing.expectEqual(.ask, p.decide(callOf(&changed, "{}", .{})).answer);
    // A risky call offers only "once".
    const r = callOf(builtin("run_command"), "{}", .{ .kind = .command, .value = "del x" });
    try testing.expectEqual(@as(usize, 1), (try p.ask(r, p.decide(r))).scopes.count());
}

test "policy: hosts are exact and the address change drops Allow" {
    var p: TestPolicy = .{};
    const c = callOf(builtin("fetch_page"), "{}", .{ .kind = .host, .value = "docs.example.com" });
    const q = try p.ask(c, p.decide(c));
    try p.answer(.owner, q.id, true, .host);
    try testing.expectEqual(.allow, p.decide(callOf(builtin("fetch_page"), "{\"x\":1}", .{ .kind = .host, .value = "DOCS.example.com" })).answer);
    try testing.expectEqual(.ask, p.decide(callOf(builtin("fetch_page"), "{}", .{ .kind = .host, .value = "evil-docs.example.com" })).answer);
    try p.setRule(.owner, 5, "mcp__s__get", .allow);
    try testing.expectEqual(.allow, p.decide(callOf(&remote, "{}", .{})).answer);
    p.serverChanged(5);
    try testing.expectEqual(.ask, p.decide(callOf(&remote, "{}", .{})).answer);
}

test "policy: the audit list has no arguments and admits its gaps" {
    var p: TestPolicy = .{};
    const c = callOf(builtin("write_file"), "{\"text\":\"sk-secret\"}", .{});
    for (0..6) |_| p.audit.note(c, p.decide(c), .decided, false);
    try testing.expect(p.audit.get(1) == null and p.audit.get(6) == null);
    var out: [400]u8 = undefined;
    const line = try p.audit.get(5).?.write(&out);
    try testing.expect(std.mem.find(u8, line, "write_file") != null and std.mem.find(u8, line, "secret") == null);
}

test "the person's screen: asked per chat and program, some things at every level" {
    var p: TestPolicy = .{};
    var tool: Tool = .{ .name = "use_computer", .effects = .{ .external = true }, .screen = .first };
    try p.setLevel(.owner, .automatic);
    try testing.expectEqual(Why.screen_first, p.decide(callOf(&tool, "{}", .{})).why);
    tool.screen = .program;
    try testing.expectEqual(Why.screen_program, p.decide(callOf(&tool, "{}", .{})).why);
    tool.screen = .free;
    try testing.expect(p.decide(callOf(&tool, "{}", .{})).answer == .allow);
    try p.setLevel(.owner, .ask);
    try testing.expect(p.decide(callOf(&tool, "{}", .{})).answer == .ask);
    try p.setLevel(.owner, .full);
    tool.screen = .risky;
    try testing.expect(p.decide(callOf(&tool, "{}", .{})).answer == .allow);
    tool.screen = .always;
    try testing.expectEqual(Why.screen_always, p.decide(callOf(&tool, "{}", .{})).why);
}
