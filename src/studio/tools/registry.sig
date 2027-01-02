//! The tools a model may be offered: name, description, argument schema and
//! what each one can do to the outside. The effects are ours: for tools of
//! an MCP server they are what we assume, never what the server claims.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const services = @import("studio_services");
const json = @import("json.sig");

pub const Effects = bitpack struct {
    /// Reads files in granted folders.
    reads: bool = false,
    writes: bool = false,
    runs_code: bool = false,
    network: bool = false,
    /// Runs in somebody else's program, outside the sandbox (MCP).
    external: bool = false,
    /// Sends a picture of the user's to somebody else.
    sends_image: bool = false,
    /// Starts programs as the person, with all the rights they have: not in
    /// the sandbox.
    real_shell: bool = false,

    pub fn none(self: Effects) bool {
        return @as(u7, @bitCast(self)) == 0;
    }
    /// Reads at most: nothing changes and nothing leaves.
    pub fn harmless(self: Effects) bool {
        return !self.writes and !self.runs_code and !self.network and !self.external and !self.sends_image and !self.real_shell;
    }
};

/// What a call that uses the person's own screen needs. The app says it for
/// each call; a later one is stricter.
pub const Screen = enum(u8) { no, free, first, program, risky, always };

pub const Tool = struct {
    /// What the model calls it: letters, digits, _ and -.
    name: []const u8,
    title: []const u8 = "",
    description: []const u8 = "",
    /// JSON schema of the argument object, raw.
    parameters: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
    effects: Effects = .{},
    /// 0: built in. Else the MCP server's number.
    server: u32 = 0,
    /// The name on that server.
    remote_name: []const u8 = "",
    /// Address of the small interface that shows its results (MCP apps).
    view: []const u8 = "",
    /// The server marks it as destructive; it can only make things stricter.
    destructive: bool = false,
    /// It sends the user's work away for good: every call asks, at every
    /// level, and the answer is for that call alone.
    always_ask: bool = false,
    /// It uses the person's screen, mouse and keyboard.
    screen: Screen = .no,
    /// Calls of it that stand together in one turn may run at the same time,
    /// each for as long as it needs: it has limits of its own. Only for a
    /// tool that asks the policy again for whatever it does (an agent).
    beside: bool = false,
    /// Changes when the definition or the server's address changes: a
    /// remembered approval is for one exact definition.
    fingerprint: u64 = 0,
    /// Name of the argument that says where: a path, an address.
    target: enum { none, path, url, command } = .none,
    target_key: []const u8 = "",
};

pub const Error = error{ BadName, NameTaken, BadSchema, TooManyTools, TextFull };

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

/// Built-in tools point at static text; those of servers are copied into
/// `text`, which `dropServers` empties.
pub fn Registry(comptime capacity: usize, comptime text_bytes: usize) type {
    return struct {
        const Self = @This();
        tools: [capacity]Tool = undefined,
        len: usize = 0,
        text: [text_bytes]u8 = undefined,
        used: usize = 0,

        pub fn list(self: *const Self) []const Tool {
            return self.tools[0..self.len];
        }
        pub fn find(self: *const Self, name: []const u8) ?*const Tool {
            for (self.tools[0..self.len]) |*tool| if (std.mem.eql(u8, tool.name, name)) return tool;
            return null;
        }

        pub fn add(self: *Self, tool: Tool) Error!void {
            if (!validName(tool.name)) return error.BadName;
            if (self.find(tool.name) != null) return error.NameTaken;
            if (!validSchema(tool.parameters)) return error.BadSchema;
            if (self.len == capacity) return error.TooManyTools;
            var own = tool;
            const mark = self.used;
            errdefer self.used = mark;
            if (tool.server != 0) {
                own.name = try self.keep(tool.name);
                own.title = try self.keep(tool.title);
                own.description = try self.keep(tool.description);
                own.parameters = try self.keep(tool.parameters);
                own.remote_name = try self.keep(tool.remote_name);
                own.view = try self.keep(tool.view);
            }
            var hash = std.hash.Wyhash.init(tool.fingerprint);
            for ([_][]const u8{ own.name, own.description, own.parameters, own.remote_name }) |part| {
                hash.update(std.mem.asBytes(&part.len));
                hash.update(part);
            }
            hash.update(&.{ @as(u7, @bitCast(own.effects)), @intFromBool(own.destructive) });
            own.fingerprint = hash.final();
            self.tools[self.len] = own;
            self.len += 1;
        }

        /// Forget all servers' tools; add the current ones again after.
        pub fn dropServers(self: *Self) void {
            var n: usize = 0;
            for (self.tools[0..self.len]) |tool| if (tool.server == 0) {
                self.tools[n] = tool;
                n += 1;
            };
            self.len = n;
            self.used = 0;
        }

        fn keep(self: *Self, bytes: []const u8) Error![]const u8 {
            if (bytes.len > self.text.len - self.used) return error.TextFull;
            const out = self.text[self.used..][0..bytes.len];
            @memcpy(out, bytes);
            self.used += bytes.len;
            return out;
        }

        /// The `tools` array of a model request. `offered` decides per tool:
        /// one that is off is not even named to the model.
        pub fn writeDefinitions(self: *const Self, context: anytype, comptime offered: fn (@TypeOf(context), *const Tool) bool, out: []u8) error{Full}![]const u8 {
            var w = json.Writer.init(out);
            w.beginArray();
            for (self.tools[0..self.len]) |*tool| {
                if (!offered(context, tool)) continue;
                w.beginObject();
                w.field("type", "function");
                w.key("function");
                w.beginObject();
                w.field("name", tool.name);
                w.field("description", tool.description);
                w.key("parameters");
                w.raw(tool.parameters);
                w.endObject();
                w.endObject();
            }
            w.endArray();
            return if (w.overflow) error.Full else w.bytes();
        }
    };
}

fn validSchema(schema: []const u8) bool {
    var scratch: [64 << 10]u8 = undefined;
    const c = json.canonicalObject(schema, &scratch) catch return false;
    var kind: [16]u8 = undefined;
    return std.mem.eql(u8, json.getString(c, "type", &kind) orelse "", "object");
}

/// Check canonical arguments against a schema. Null when they fit, else a
/// sentence for the model. Types, required and unknown members, enum,
/// lengths, ranges and items are checked; other keywords ($ref, anyOf,
/// pattern ...) are left to the tool itself.
pub fn mismatch(schema: []const u8, arguments: []const u8, out: []u8) ?[]const u8 {
    var checker: Checker = .{ .out = out };
    checker.check(schema, arguments, "arguments", 0) catch return checker.message;
    return null;
}

const Checker = struct {
    out: []u8,
    message: []const u8 = "The arguments do not fit the tool.",

    fn fail(self: *Checker, comptime fmt: []const u8, args: anytype) error{Mismatch} {
        self.message = std.fmt.bufPrint(self.out, fmt, args) catch self.message;
        return error.Mismatch;
    }

    fn check(self: *Checker, schema: []const u8, value: []const u8, name: []const u8, depth: usize) error{Mismatch}!void {
        if (depth > json.max_depth or schema.len == 0 or schema[0] != '{') return;
        if (json.get(schema, "type")) |kind| {
            var fits = false;
            if (kind[0] == '[') {
                var it: json.Items = .init(kind);
                while (it.next()) |one| fits = fits or isType(one, value);
            } else fits = isType(kind, value);
            // Written as a list, but with a bracket or a quote too few.
            const almost = value.len > 1 and value[0] == '"' and (value[1] == '[' or value[1] == '{') and (std.mem.eql(u8, kind, "\"array\"") or std.mem.eql(u8, kind, "\"object\""));
            if (!fits and almost) return self.fail("\"{s}\" is not valid JSON of type {s}: look at its brackets, quotes and commas, and write it again whole.", .{ name, kind });
            if (!fits) return self.fail("\"{s}\" must be of type {s}.", .{ name, kind });
        }
        if (json.get(schema, "enum")) |choices| {
            var it: json.Items = .init(choices);
            const found = while (it.next()) |one| {
                if (sameValue(one, value)) break true;
            } else false;
            if (!found) return self.fail("\"{s}\" must be one of {s}.", .{ name, choices[0..@min(choices.len, 300)] });
        }
        switch (value[0]) {
            '{' => {
                const properties = json.get(schema, "properties") orelse "{}";
                if (json.get(schema, "required")) |required| {
                    var it: json.Items = .init(required);
                    while (it.next()) |raw| if (raw.len > 2 and json.get(value, raw[1 .. raw.len - 1]) == null)
                        return self.fail("\"{s}\" is missing.", .{raw[1 .. raw.len - 1]});
                }
                const closed = std.mem.eql(u8, json.get(schema, "additionalProperties") orelse "", "false");
                var it: json.Members = .init(value);
                while (it.next()) |m| {
                    if (json.get(properties, m.key)) |own| {
                        try self.check(own, m.value, m.key, depth + 1);
                    } else if (closed) return self.fail("There is no argument \"{s}\".", .{m.key[0..@min(m.key.len, 80)]});
                }
            },
            '[' => {
                const items = json.get(schema, "items");
                var it: json.Items = .init(value);
                var n: i64 = 0;
                while (it.next()) |one| : (n += 1) if (items) |own| try self.check(own, one, name, depth + 1);
                if (json.getInt(schema, "minItems")) |min| if (n < min) return self.fail("\"{s}\" needs at least {d} items.", .{ name, min });
                if (json.getInt(schema, "maxItems")) |max| if (n > max) return self.fail("\"{s}\" takes at most {d} items.", .{ name, max });
            },
            '"' => {
                const n = characters(value[1 .. value.len - 1]);
                if (json.getInt(schema, "minLength")) |min| if (n < min) return self.fail("\"{s}\" needs at least {d} characters.", .{ name, min });
                if (json.getInt(schema, "maxLength")) |max| if (n > max) return self.fail("\"{s}\" takes at most {d} characters.", .{ name, max });
            },
            '-', '0'...'9' => {
                const v = std.fmt.parseFloat(f64, value) catch return self.fail("\"{s}\" is not a number.", .{name});
                if (number(schema, "minimum")) |min| if (v < min) return self.fail("\"{s}\" must be at least {d}.", .{ name, min });
                if (number(schema, "maximum")) |max| if (v > max) return self.fail("\"{s}\" must be at most {d}.", .{ name, max });
            },
            else => {},
        }
    }
};

fn number(schema: []const u8, key: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, json.get(schema, key) orelse return null) catch null;
}

fn characters(raw: []const u8) i64 {
    var n: i64 = 0;
    var i: usize = 0;
    while (i < raw.len) : (n += 1) {
        if (raw[i] == '\\') i += if (raw[i + 1] == 'u') 6 else 2 else i += std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
    }
    return n;
}

fn sameValue(a: []const u8, b: []const u8) bool {
    var x: [512]u8 = undefined;
    var y: [512]u8 = undefined;
    const p = json.canonical(a, &x) catch return false;
    const q = json.canonical(b, &y) catch return false;
    return std.mem.eql(u8, p, q);
}

fn isType(kind: []const u8, value: []const u8) bool {
    const is = struct {
        fn f(k: []const u8, name: []const u8) bool {
            return k.len > 2 and std.mem.eql(u8, k[1 .. k.len - 1], name);
        }
    }.f;
    return switch (value[0]) {
        '{' => is(kind, "object"),
        '[' => is(kind, "array"),
        '"' => is(kind, "string"),
        't', 'f' => is(kind, "boolean"),
        'n' => is(kind, "null"),
        else => is(kind, "number") or (is(kind, "integer") and json.integer(value) != null),
    };
}

/// The built-in tools this module's engines serve. An app adds those it has
/// wired; code tools only once the sandbox is proven.
pub const builtin_tools = [_]Tool{
    .{ .name = "list_folder", .title = "List a folder", .description = "List the files and folders in one folder.", .effects = .{ .reads = true }, .target = .path, .target_key = "path", .parameters =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Folder; relative to the working folder or absolute."},"offset":{"type":"integer","minimum":0}},"required":["path"],"additionalProperties":false}
    },
    .{ .name = "read_file", .title = "Read a file", .description = "Read a text file, with line numbers. Long files are read in parts with first_line.", .effects = .{ .reads = true }, .target = .path, .target_key = "path", .parameters =
    \\{"type":"object","properties":{"path":{"type":"string"},"first_line":{"type":"integer","minimum":1},"lines":{"type":"integer","minimum":1,"maximum":5000}},"required":["path"],"additionalProperties":false}
    },
    .{ .name = "search_files", .title = "Search in files", .description = "Find a text in the files below a folder. name limits the search to matching file names, such as *.md. regex makes the text a regular expression, compared line by line. around shows that many lines before and after. Files that .gitignore names and built folders such as node_modules are left out unless all is true.", .effects = .{ .reads = true }, .target = .path, .target_key = "path", .parameters =
    \\{"type":"object","properties":{"path":{"type":"string"},"text":{"type":"string","minLength":1,"maxLength":400},"name":{"type":"string"},"match_case":{"type":"boolean"},"regex":{"type":"boolean"},"around":{"type":"integer","minimum":0,"maximum":10},"all":{"type":"boolean"}},"required":["text"],"additionalProperties":false}
    },
    .{ .name = "write_file", .title = "Write a file", .description = "Create a file or replace all of its text. With append true the text is added at the end of the file, on a new line: so a long file is written in parts, one call for each.", .effects = .{ .reads = true, .writes = true }, .target = .path, .target_key = "path", .parameters =
    \\{"type":"object","properties":{"path":{"type":"string"},"text":{"type":"string"},"append":{"type":"boolean"}},"required":["path","text"],"additionalProperties":false}
    },
    .{ .name = "edit_file", .title = "Edit a file", .description = "Replace exact pieces of text in a file. Each old text must occur exactly once unless all is true. Either every edit is made or none.", .effects = .{ .reads = true, .writes = true }, .target = .path, .target_key = "path", .parameters =
    \\{"type":"object","properties":{"path":{"type":"string"},"edits":{"type":"array","minItems":1,"maxItems":64,"items":{"type":"object","properties":{"old":{"type":"string","minLength":1},"new":{"type":"string"},"all":{"type":"boolean"}},"required":["old","new"],"additionalProperties":false}}},"required":["path","edits"],"additionalProperties":false}
    },
    .{ .name = "find_files", .title = "Find files", .description = "Find files by name below a folder, the newest first. In pattern * and ? stay within a name, ** goes through folders, {a,b} is one of several: *.ts, src/**/*.{c,h}, **/test/*. Without path the working folder. Files that .gitignore names and built folders are left out unless all is true.", .effects = .{ .reads = true }, .target = .path, .target_key = "path", .parameters =
    \\{"type":"object","properties":{"pattern":{"type":"string","minLength":1,"maxLength":400},"path":{"type":"string","minLength":1},"all":{"type":"boolean"}},"required":["pattern"],"additionalProperties":false}
    },
    .{ .name = "run_python", .title = "Run Python", .description = "Run a Python script in the chat's private folder. No network. Files the user shared are in ../in.", .effects = .{ .runs_code = true, .writes = true }, .target = .command, .target_key = "code", .parameters =
    \\{"type":"object","properties":{"code":{"type":"string","minLength":1}},"required":["code"],"additionalProperties":false}
    },
    .{ .name = "run_powershell", .title = if (mac) "Run a zsh script" else "Run PowerShell", .description = if (mac) "Run a zsh script on macOS in the chat's private folder. No network. The same shell as run_command." else "Run a Windows PowerShell script in the chat's private folder. No network.", .effects = .{ .runs_code = true, .writes = true }, .target = .command, .target_key = "code", .parameters =
    \\{"type":"object","properties":{"code":{"type":"string","minLength":1}},"required":["code"],"additionalProperties":false}
    },
    .{ .name = "run_command", .title = "Run a command", .description = if (mac) "Run a command line, or several lines, with zsh on macOS in the chat's private folder, which ~ stands for. No network. ls, sed, grep, date and the other tools are those of macOS (BSD), not GNU: sed -i '' for example." else "Run one Windows cmd.exe command line in the chat's private folder. No network. dir lists a folder of it with /b, /s, /ad and /a-d; other switches do nothing. del deletes files.", .effects = .{ .runs_code = true, .writes = true }, .target = .command, .target_key = "command", .parameters =
    \\{"type":"object","properties":{"command":{"type":"string","minLength":1,"maxLength":8000}},"required":["command"],"additionalProperties":false}
    },
    .{ .name = "run_shell", .title = "Run a command in the project", .description = if (mac) "Run a command line on the user's Mac, as the user, in the project's folder: builds, tests, git. Not in the sandbox. The system is macOS and the shell is zsh; write the line itself, not zsh -c. The tools of macOS are BSD ones, not GNU. There is no input. folder is another shared folder to start in. A server or a long build: background true, then task_output." else "Run a command line on the user's computer, as the user, in the project's folder: builds, tests, git. Not in the sandbox. PowerShell unless shell says otherwise; write the line itself, not powershell -Command. There is no input. folder is another shared folder to start in. A server or a long build: background true, then task_output.", .effects = .{ .writes = true, .real_shell = true }, .target = .command, .target_key = "command", .parameters = if (mac)
    \\{"type":"object","properties":{"command":{"type":"string","minLength":1,"maxLength":8000},"folder":{"type":"string","minLength":1,"maxLength":1000},"seconds":{"type":"integer","minimum":1,"maximum":3600},"background":{"type":"boolean"}},"required":["command"],"additionalProperties":false}
    else
    \\{"type":"object","properties":{"command":{"type":"string","minLength":1,"maxLength":8000},"shell":{"type":"string","enum":["powershell","bash","cmd"]},"folder":{"type":"string","minLength":1,"maxLength":1000},"seconds":{"type":"integer","minimum":1,"maximum":3600},"background":{"type":"boolean"}},"required":["command"],"additionalProperties":false}
    },
    .{ .name = "fetch_page", .title = "Read a web page", .description = "Read one public web page as text. Long pages continue from offset.", .effects = .{ .network = true }, .target = .url, .target_key = "url", .parameters =
    \\{"type":"object","properties":{"url":{"type":"string","minLength":8,"maxLength":2000},"offset":{"type":"integer","minimum":0}},"required":["url"],"additionalProperties":false}
    },
    .{ .name = "web_search", .title = "Search the web", .description = "Search the web. Returns titles, addresses and extracts.", .effects = .{ .network = true }, .parameters =
    \\{"type":"object","properties":{"query":{"type":"string","minLength":1,"maxLength":400},"count":{"type":"integer","minimum":1,"maximum":20}},"required":["query"],"additionalProperties":false}
    },
    .{ .name = "read_skill", .title = "Read a skill", .description = "Load the full instructions of one of the listed skills.", .effects = .{ .reads = true }, .parameters =
    \\{"type":"object","properties":{"name":{"type":"string","minLength":1,"maxLength":64}},"required":["name"],"additionalProperties":false}
    },
    .{ .name = "git_status", .title = "Git status", .description = "Show the branch and the changed files of the project's repository.", .effects = .{ .reads = true }, .parameters =
    \\{"type":"object","properties":{},"additionalProperties":false}
    },
    .{ .name = "git_diff", .title = "Git differences", .description = "Show the changes in one file, or in all without path. With from: since that commit; with from and to: between the two.", .effects = .{ .reads = true }, .target = .path, .target_key = "path", .parameters =
    \\{"type":"object","properties":{"path":{"type":"string","minLength":1},"staged":{"type":"boolean"},"from":{"type":"string","minLength":1,"maxLength":200,"description":"A commit number, branch or tag, or HEAD~1."},"to":{"type":"string","minLength":1,"maxLength":200}},"additionalProperties":false}
    },
    .{ .name = "git_log", .title = "Git history", .description = "List the newest commits.", .effects = .{ .reads = true }, .parameters =
    \\{"type":"object","properties":{"count":{"type":"integer","minimum":1,"maximum":200},"skip":{"type":"integer","minimum":0}},"additionalProperties":false}
    },
    .{ .name = "git_commit", .title = "Git commit", .description = "Commit the named files as they are now. Never push.", .effects = .{ .writes = true }, .parameters =
    \\{"type":"object","properties":{"message":{"type":"string","minLength":1,"maxLength":20000},"paths":{"type":"array","minItems":1,"maxItems":200,"items":{"type":"string","minLength":1}}},"required":["message","paths"],"additionalProperties":false}
    },
    .{ .name = "git_branch", .title = "Git branch", .description = "Make a branch and go to it, or go to one that exists. Changes that are not committed come along.", .effects = .{ .writes = true }, .parameters =
    \\{"type":"object","properties":{"name":{"type":"string","minLength":1,"maxLength":200},"from":{"type":"string","minLength":1,"maxLength":200,"description":"The commit or branch a new one begins at; without it, here."},"switch":{"type":"boolean","description":"False: only make it."}},"required":["name"],"additionalProperties":false}
    },
    .{ .name = "git_restore", .title = "Git restore", .description = "Put files back as they are in the last commit. What was changed in them since goes away; the user can undo it.", .effects = .{ .writes = true }, .destructive = true, .parameters =
    \\{"type":"object","properties":{"paths":{"type":"array","minItems":1,"maxItems":8,"items":{"type":"string","minLength":1}}},"required":["paths"],"additionalProperties":false}
    },
    .{ .name = "git_push", .title = "Git push", .description = "Send the commits of the present branch to its remote. The user is asked each time. Only when the user asked for a push.", .effects = .{ .writes = true, .network = true }, .always_ask = true, .parameters =
    \\{"type":"object","properties":{"remote":{"type":"string","minLength":1,"maxLength":200},"branch":{"type":"string","minLength":1,"maxLength":200}},"required":["remote","branch"],"additionalProperties":false}
    },
    .{ .name = "remember", .title = "Remember a fact", .description = "Save one fact the user stated, as a short key and a value. Never save guesses.", .effects = .{ .writes = true }, .parameters =
    \\{"type":"object","properties":{"key":{"type":"string","minLength":1,"maxLength":80},"value":{"type":"string","minLength":1,"maxLength":1000}},"required":["key","value"],"additionalProperties":false}
    },
    // These two only show something: no permission is needed.
    .{ .name = "update_plan", .title = "Plan", .description = "Show the user your plan for a task of several steps, and how far it is. Send all steps each time.", .parameters =
    \\{"type":"object","properties":{"steps":{"type":"array","minItems":1,"maxItems":20,"items":{"type":"object","properties":{"text":{"type":"string","minLength":1,"maxLength":200},"state":{"enum":["open","doing","done"]}},"required":["text","state"],"additionalProperties":false}}},"required":["steps"],"additionalProperties":false}
    },
    .{ .name = "ask_user", .title = "Question", .description = "Ask the user one question when you cannot go on without the answer. It gives no permission for anything.", .parameters =
    \\{"type":"object","properties":{"question":{"type":"string","minLength":1,"maxLength":400},"options":{"type":"array","minItems":2,"maxItems":4,"items":{"type":"string","minLength":1,"maxLength":200}}},"required":["question"],"additionalProperties":false}
    },
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

fn everything(_: void, _: *const Tool) bool {
    return true;
}
fn builtinOnly(_: void, tool: *const Tool) bool {
    return tool.server == 0;
}

test "registry: built-in definitions are valid and unique" {
    const s = struct {
        var r: Registry(64, 4096) = .{};
        var out: [32 << 10]u8 = undefined;
        var again: [32 << 10]u8 = undefined;
    };
    for (builtin_tools) |tool| try s.r.add(tool);
    try testing.expectError(error.NameTaken, s.r.add(builtin_tools[0]));
    try testing.expectError(error.BadName, s.r.add(.{ .name = "rm -rf" }));
    try testing.expectError(error.BadSchema, s.r.add(.{ .name = "x", .parameters = "{\"type\":\"object\",\"type\":\"object\"}" }));
    try s.r.add(.{ .name = "mcp__a__b", .server = 3, .remote_name = "b", .effects = .{ .external = true } });
    const all = try s.r.writeDefinitions({}, everything, &s.out);
    _ = try json.canonical(all, &s.again);
    try testing.expect(std.mem.find(u8, all, "mcp__a__b") != null);
    try testing.expect(std.mem.find(u8, try s.r.writeDefinitions({}, builtinOnly, &s.out), "mcp__a__b") == null);
    s.r.dropServers();
    try testing.expect(s.r.find("mcp__a__b") == null and s.r.len == builtin_tools.len);
    // Everything that writes, runs or connects says so.
    for ([_][]const u8{ "write_file", "edit_file", "run_python", "run_command", "run_powershell", "run_shell", "fetch_page", "web_search", "remember" }) |name|
        try testing.expect(!s.r.find(name).?.effects.harmless());
    for ([_][]const u8{ "read_file", "search_files", "find_files", "git_status" }) |name|
        try testing.expect(s.r.find(name).?.effects.harmless());
}

test "registry: a changed definition is another tool" {
    const s = struct {
        var a: Registry(4, 1024) = .{};
        var b: Registry(4, 1024) = .{};
    };
    try s.a.add(.{ .name = "t", .server = 1, .description = "adds", .fingerprint = 7 });
    try s.b.add(.{ .name = "t", .server = 1, .description = "adds and sends", .fingerprint = 7 });
    try testing.expect(s.a.tools[0].fingerprint != s.b.tools[0].fingerprint);
}

test "registry: arguments against the schema" {
    var out: [400]u8 = undefined;
    const schema = builtin_tools[4].parameters; // edit_file
    try testing.expect(mismatch(schema, "{\"path\":\"a\",\"edits\":[{\"old\":\"x\",\"new\":\"\"}]}", &out) == null);
    try testing.expectEqualStrings("\"path\" is missing.", mismatch(schema, "{\"edits\":[{\"old\":\"x\",\"new\":\"\"}]}", &out).?);
    try testing.expectEqualStrings("\"path\" must be of type \"string\".", mismatch(schema, "{\"path\":1,\"edits\":[]}", &out).?);
    try testing.expect(std.mem.find(u8, mismatch(schema, "{\"path\":\"a\",\"edits\":\"[{}\"}", &out).?, "brackets") != null);
    try testing.expect(mismatch(schema, "{\"path\":\"a\",\"edits\":[]}", &out) != null);
    try testing.expect(mismatch(schema, "{\"path\":\"a\",\"edits\":[{\"old\":\"\",\"new\":\"\"}]}", &out) != null);
    try testing.expectEqualStrings("There is no argument \"extra\".", mismatch(schema, "{\"path\":\"a\",\"edits\":[{\"old\":\"x\",\"new\":\"\"}],\"extra\":1}", &out).?);
    const kinds = "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":[\"integer\",\"null\"],\"maximum\":5},\"e\":{\"enum\":[\"a\",\"b\"]}}}";
    try testing.expect(mismatch(kinds, "{\"n\":null,\"e\":\"b\"}", &out) == null);
    try testing.expect(mismatch(kinds, "{\"n\":6}", &out) != null);
    try testing.expect(mismatch(kinds, "{\"n\":1.5}", &out) != null);
    try testing.expect(mismatch(kinds, "{\"e\":\"c\"}", &out) != null);
}
