//! A text engine without a model, for testing an app against
//! engine_protocol: scripted answers, delays, errors and crashes. The
//! serving loop is the one the real engines use; a token here is one byte.
//!
//!   fake_engine [--scenario NAME] [--model NAME] [--context N]
//!               [--load-ms N] [--token-ms N] [--prefill-ms N] [--vision 0]
//!               [--tools 0]
//!   fake_engine --show-template PATH | --check-template FILE
//!                 one line, as decoder_engine says it: a short template; and
//!                 an error when the file opens more than it closes
//!
//! Without a scenario the last user message says what to do, so one running
//! engine can show everything:
//!
//!   (anything)      reasoning when asked for, then the message back
//!   /long N         N tokens of text
//!   /think N        with thinking on, N tokens of it before the answer
//!   /say TEXT       TEXT as the model's raw output, markers included
//!   /tool           a call of the first tool offered
//!   /steps A        A, B and so on, divided by lines of three hyphens, as
//!   ---             the raw output of the answers that follow: one for each
//!   B               turn of a reply with tools, then as usual
//!   /error          the engine fails while it answers, and goes on
//!   /crash          the engine faults while it answers
//!   /exit N         the engine ends with that code while it answers
//!
//! Pictures are opened as a real engine would, by their headers alone: with
//! some in the last user message, the plain answer begins with a line for
//! each, "Picture 1: PNG, 640 x 480.", and a file that is missing or no
//! picture is refused with the real codes. --vision 0 plays an engine that
//! has no eyes, --tools 0 one whose model can not use tools.
//!
//! Scenarios, about the process itself:
//!
//!   load-error      an error instead of ready, exit code 1
//!   load-crash      a fault while loading
//!   garbage         lines that are not the protocol, then as usual
//!   hang            ready, then never reads again
//!   close-output    ready, then its output ends and it stays
//!   flood           ready, then events as fast as they are taken
//!   big-delta       ready, then one delta of 100,000 bytes, then as usual
const std = @import("std");
const protocol = @import("engine_protocol");
const chat = @import("chat_encode");
const serve = @import("engine_serve");
const stdio = @import("engine_stdio");

const max_context = 1 << 17;
/// Bytes, then the markers, then the two around a picture.
const vision_start = 256 + chat.markers.len;
const vision_end = vision_start + 1;
const vocabulary = vision_end + 1;
/// A picture is two tokens: one that says so, and one with its number.
const picture_token: u32 = 1 << 31;

pub const Codec = struct {
    pub fn encode(_: *Codec, text: []const u8, out: []u32) error{TokenCapacity}!usize {
        if (text.len > out.len) return error.TokenCapacity;
        for (text, out[0..text.len]) |byte, *token| token.* = byte;
        return text.len;
    }
    pub fn special(_: *Codec, text: []const u8) ?u32 {
        for (chat.markers, 256..) |marker, id| if (std.mem.eql(u8, marker, text)) return @intCast(id);
        if (std.mem.eql(u8, text, chat.vision_start)) return vision_start;
        if (std.mem.eql(u8, text, chat.vision_end)) return vision_end;
        return null;
    }
    pub fn decode(_: *Codec, token: u32, out: []u8) error{UnknownToken}![]const u8 {
        if (token < 256) {
            out[0] = @intCast(token);
            return out[0..1];
        }
        if (token >= vocabulary) return error.UnknownToken;
        if (token >= vision_start) return out[0..0];
        const text = chat.markers[token - 256];
        // The control tokens show nothing; the others are text, as in Qwen.
        if (text[1] == '|') return out[0..0];
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    pub fn size(_: *const Codec) usize {
        return vocabulary;
    }
};

/// Plays a script picked from the prompt. It checks what it is given the
/// way a recurrent model would suffer from it: every token once, in order.
pub const Backend = struct {
    pub const ends_thinking = true;
    host: ?*stdio.Host = null,
    /// To open pictures with; null: no eyes.
    io: ?std.Io = null,
    seen_pictures: [protocol.max_pictures]Seen = @splat(.{}),
    seen_count: usize = 0,
    message: [max_context]u8 = undefined,
    token_ms: u32 = 0,
    prefill_ms: u32 = 0,
    history: [max_context]u8 = undefined,
    len: usize = 0,
    script: [32 << 10]u8 = undefined,
    script_len: usize = 0,
    /// Markers in the script from here on are only text.
    plain: usize = 0,
    long: usize = 0,
    at: usize = 0,
    last: u32 = 0,
    end: enum { stop, fail, crash, exit } = .stop,
    exit_code: u8 = 0,
    logit: [vocabulary]f32 = undefined,
    resets: usize = 0,

    const im_end = 257;
    const Seen = struct { key: u64 = 0, png: bool = false, width: u32 = 0, height: u32 = 0 };

    pub fn sees(self: *const Backend) bool {
        return self.io != null;
    }

    pub fn loadPicture(self: *Backend, _: bool, source: protocol.Picture.Source) ![2]u32 {
        const io = self.io.?;
        var head: [24]u8 = @splat(0);
        const key = switch (source) {
            .path => |path| key: {
                const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.Unreadable;
                defer file.close(io);
                _ = file.readPositionalAll(io, &head, 0) catch return error.Unreadable;
                break :key std.hash.Wyhash.hash(0, path);
            },
            .data => |data| key: {
                const decoder = std.base64.standard.Decoder;
                if (decoder.calcSizeForSlice(data)) |_| {} else |_| return error.Unreadable;
                const some = data[0..@min(data.len, head.len / 3 * 4)];
                decoder.decode(head[0 .. decoder.calcSizeForSlice(some) catch return error.Unreadable], some) catch return error.Unreadable;
                break :key std.hash.Wyhash.hash(1, data);
            },
        };
        var seen: Seen = .{ .key = key };
        if (std.mem.startsWith(u8, &head, "\x89PNG")) {
            seen = .{ .key = key, .png = true, .width = std.mem.readInt(u32, head[16..20], .big), .height = std.mem.readInt(u32, head[20..24], .big) };
        } else if (!std.mem.startsWith(u8, &head, "\xff\xd8")) return error.UnknownFormat;
        const at = for (self.seen_pictures[0..@min(self.seen_count, self.seen_pictures.len)], 0..) |old, i| {
            if (old.key == key) break i;
        } else at: {
            // Numbers go round: the oldest picture is forgotten.
            defer self.seen_count += 1;
            break :at self.seen_count % self.seen_pictures.len;
        };
        self.seen_pictures[at] = seen;
        return .{ picture_token | @as(u32, @intCast(at)) << 1, 2 };
    }

    pub fn reset(self: *Backend) !void {
        self.len = 0;
        self.resets += 1;
    }

    pub fn prefill(self: *Backend, rest: []const u32, control: serve.Control) !serve.Chunk {
        const n = @min(rest.len, 256);
        for (rest[0..n]) |token| try self.see(token);
        if (self.host) |host| {
            var left = self.prefill_ms;
            while (left != 0) {
                const part = @min(left, 10);
                host.sleepMs(part);
                left -= part;
                if (control.stop(0)) return error.Cancelled;
            }
        }
        if (n < rest.len) return .{ .read = n };
        self.write();
        return .{ .read = n, .token = try self.next() };
    }

    pub fn advance(self: *Backend, history: []const u32, left: usize, greedy: bool) !serve.Step {
        if (history.len != self.len + 1) return error.WrongPosition;
        if (self.host) |host| host.sleepMs(self.token_ms);
        try self.see(history[self.len]);
        var step: serve.Step = .{ .next = try self.next() };
        // Ahead by one now and then, as a drafting engine is.
        if (greedy and left >= 1 and self.at % 3 == 0 and step.next < 128) {
            step.accepted[0] = step.next;
            step.count = 1;
            try self.see(step.next);
            step.next = try self.next();
        }
        return step;
    }

    pub fn logits(self: *Backend) ![]const f32 {
        @memset(&self.logit, -20);
        self.logit[self.last] = 20;
        return &self.logit;
    }

    fn see(self: *Backend, token: u32) !void {
        const picture = token & picture_token != 0;
        if (!picture and token >= vocabulary) return error.UnknownToken;
        if (self.len == self.history.len) return error.ContextFull;
        // Markers as bytes that text here has no use for.
        self.history[self.len] = if (picture)
            (if (token & 1 == 0) 0xf5 else @intCast('A' + (token >> 1 & 63)))
        else if (token < 256)
            @intCast(token)
        else if (token >= vision_start) @intCast(token - vision_start + 0xf6) else @intCast(token - 256 + 0xf8);
        self.len += 1;
    }

    fn next(self: *Backend) !u32 {
        defer self.at += 1;
        self.last = token: {
            if (self.at < self.script_len) {
                const rest = self.script[self.at..self.script_len];
                if (self.at < self.plain) for (chat.markers, 256..) |marker, id| if (std.mem.startsWith(u8, rest, marker)) {
                    self.at += marker.len - 1;
                    break :token @intCast(id);
                };
                break :token rest[0];
            }
            if (self.at < self.long) break :token "lorem ipsum "[self.at % 12];
            switch (self.end) {
                .stop => {},
                .fail => return error.ScriptedFailure,
                .crash => @as(*allowzero volatile u8, @ptrFromInt(0)).* = 1,
                .exit => std.process.exit(self.exit_code),
            }
            break :token im_end;
        };
        return self.last;
    }

    /// Choose the answer to what was read.
    fn write(self: *Backend) void {
        self.at = 0;
        self.script_len = 0;
        self.long = 0;
        self.plain = self.script.len;
        self.end = .stop;
        const seen = self.history[0..self.len];
        const open = "\xf8user\n";
        const thinking = std.mem.endsWith(u8, seen, "\xfa") or std.mem.endsWith(u8, seen, "\xfa\n");
        const from = if (std.mem.lastIndexOf(u8, seen, open)) |at| at + open.len else seen.len;
        const to = std.mem.indexOfScalarPos(u8, seen, from, 0xf9) orelse seen.len;
        // The pictures' numbers apart from the text.
        var shown: [protocol.max_pictures]u8 = undefined;
        var shown_count: usize = 0;
        var kept: usize = 0;
        var i = from;
        while (i < to) : (i += 1) {
            if (seen[i] == 0xf6 and to - i >= 4 and shown_count < shown.len) {
                shown[shown_count] = seen[i + 2] - 'A';
                shown_count += 1;
                i += 3;
                continue;
            }
            self.message[kept] = seen[i];
            kept += 1;
        }
        const message = self.message[0..kept];
        const argument = if (std.mem.indexOfScalar(u8, message, ' ')) |at| message[at + 1 ..] else "";
        const count = std.fmt.parseInt(usize, argument[0 .. std.mem.indexOfScalar(u8, argument, ' ') orelse argument.len], 10) catch 0;
        if (thinking) {
            if (std.mem.startsWith(u8, message, "/think ")) {
                // Four-byte characters, for a budget that ends inside one.
                while (self.script_len + 4 <= count) self.say("\u{1F600}");
                self.say("</think>\n\n");
            } else self.say("Let me think: \u{e9}\u{1F600}.</think>\n\n");
        }
        if (toolStep(seen)) |text| return self.say(text);
        if (std.mem.startsWith(u8, message, "/long")) {
            self.long = self.script_len + count;
        } else if (std.mem.startsWith(u8, message, "/say ")) {
            self.say(argument);
        } else if (std.mem.eql(u8, message, "Where is which text in this picture?")) {
            // Two signs, in thousandths of the picture: left, top, right, bottom.
            self.say("100,100,900,300|Good morning\n100,560,900,760|The harbour is closed today");
        } else if (std.mem.eql(u8, message, "/tool")) {
            self.say("I will look.\n\n<tool_call>\n<function=");
            const key = "\"name\": \"";
            const name = if (std.mem.indexOf(u8, seen, key)) |at| at + key.len else null;
            self.say(if (name) |at| seen[at .. std.mem.indexOfScalarPos(u8, seen, at, '"') orelse at] else "none");
            self.say(">\n<parameter=query>\nsig\n</parameter>\n</function>\n</tool_call>");
        } else {
            self.plain = self.script_len;
            for (shown[0..shown_count], 1..) |which, number| {
                const seen_one = self.seen_pictures[which];
                var text: [96]u8 = undefined;
                self.say(if (seen_one.png)
                    std.fmt.bufPrint(&text, "Picture {d}: PNG, {d} x {d}.\n", .{ number, seen_one.width, seen_one.height }) catch unreachable
                else
                    std.fmt.bufPrint(&text, "Picture {d}: JPEG.\n", .{number}) catch unreachable);
            }
            self.say("You said: ");
            self.say(message);
            if (std.mem.eql(u8, message, "/error")) self.end = .fail;
            if (std.mem.eql(u8, message, "/crash")) self.end = .crash;
            if (std.mem.startsWith(u8, message, "/exit")) {
                self.end = .exit;
                self.exit_code = @truncate(count);
            }
        }
    }

    /// The piece of the newest /steps whose turn it is.
    fn toolStep(seen: []const u8) ?[]const u8 {
        const open = "\xf8user\n/steps ";
        const from = (std.mem.lastIndexOf(u8, seen, open) orelse return null) + open.len;
        const to = std.mem.indexOfScalarPos(u8, seen, from, 0xf9) orelse seen.len;
        // The answer that begins now has its opening already.
        const turn = std.mem.count(u8, seen[to..], "\xf8assistant\n");
        if (turn == 0) return null;
        var it = std.mem.splitSequence(u8, seen[from..to], "\n---\n");
        for (1..turn) |_| _ = it.next() orelse return null;
        return it.next();
    }

    fn say(self: *Backend, text: []const u8) void {
        const n = @min(text.len, self.script.len - self.script_len);
        @memcpy(self.script[self.script_len..][0..n], text[0..n]);
        self.script_len += n;
    }
};

const Server = serve.Server(Backend, Codec, stdio.Host, max_context, vocabulary);
var server: Server = undefined;
var backend: Backend = .{};
var codec: Codec = .{};
var streams: stdio.Host = undefined;
var line: [protocol.max_line + 1]u8 = undefined;
var big: [100_000]u8 = undefined;
const scripted_template = "{% for message in messages %}{{ message.role }}: {{ message.content }}\n{% endfor %}";

const Scenario = enum { none, @"load-error", @"load-crash", garbage, hang, @"close-output", flood, @"big-delta" };

const Options = struct {
    scenario: Scenario = .none,
    model: []const u8 = "Fake 1B",
    context: u32 = 4096,
    load_ms: u32 = 0,
    vision: bool = true,
    tools: bool = true,
};

fn wrong(message: []const u8) noreturn {
    std.debug.print("fake_engine: {s}\n", .{message});
    std.process.exit(2);
}

fn emit(event: protocol.Event) !void {
    try streams.write(try protocol.writeEvent(&line, event));
}

pub fn main(init: std.process.Init) !u8 {
    var options: Options = .{};
    var text: [8 << 10]u8 = undefined;
    var used: usize = 0;
    var show = false;
    var check: []const u8 = "";
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator()) catch wrong("cannot read the arguments");
    defer args.deinit();
    _ = args.next();
    while (args.next()) |name| {
        const given = args.next() orelse wrong("an option needs a value");
        if (given.len > text.len - used) wrong("the arguments are too long");
        const value = text[used..][0..given.len];
        @memcpy(value, given);
        used += given.len;
        const Option = enum { @"--scenario", @"--model", @"--context", @"--load-ms", @"--token-ms", @"--prefill-ms", @"--vision", @"--tools", @"--show-template", @"--check-template" };
        const number = std.fmt.parseInt(u32, value, 10) catch null;
        switch (std.meta.stringToEnum(Option, name) orelse wrong("unknown option")) {
            .@"--scenario" => options.scenario = std.meta.stringToEnum(Scenario, value) orelse wrong("unknown scenario"),
            .@"--model" => options.model = value,
            .@"--context" => options.context = number orelse wrong("--context takes a number"),
            .@"--load-ms" => options.load_ms = number orelse wrong("--load-ms takes a number"),
            .@"--token-ms" => backend.token_ms = number orelse wrong("--token-ms takes a number"),
            .@"--vision" => options.vision = (number orelse wrong("--vision takes 0 or 1")) != 0,
            .@"--tools" => options.tools = (number orelse wrong("--tools takes 0 or 1")) != 0,
            .@"--show-template" => show = true,
            .@"--check-template" => check = value,
            .@"--prefill-ms" => backend.prefill_ms = number orelse wrong("--prefill-ms takes a number"),
        }
    }
    streams = try .open();
    if (show) {
        try streams.write(try protocol.writeTemplate(&line, .{ .thinking = true, .tools = false, .text = scripted_template }));
        return 0;
    }
    if (check.len != 0) {
        const given = std.Io.Dir.cwd().readFile(init.io, check, &big) catch "{%";
        if (std.mem.count(u8, given, "{%") == std.mem.count(u8, given, "%}")) {
            try streams.write(try protocol.writeTemplate(&line, .{}));
            return 0;
        }
        try emit(.{ .failed = .{ .id = null, .code = protocol.code.load_failed, .message = "the template opens a block that has no end" } });
        return 1;
    }
    backend.host = &streams;
    if (options.vision) backend.io = init.io;
    std.debug.print("fake_engine: loading\n", .{});
    for (0..5) |step| {
        try emit(.{ .loading = @as(f32, @floatFromInt(step)) / 4 });
        streams.sleepMs(options.load_ms / 5);
        if (step == 2) switch (options.scenario) {
            .@"load-error" => {
                try emit(.{ .failed = .{ .id = null, .code = protocol.code.load_failed, .message = "scripted: the model file is damaged" } });
                return 1;
            },
            .@"load-crash" => @as(*allowzero volatile u8, @ptrFromInt(0)).* = 1,
            else => {},
        };
    }
    server.init(&backend, &codec, &streams, .{ .model = options.model, .context = options.context, .load_ms = options.load_ms, .dialect = .qwen4, .tools = options.tools }) catch wrong("--context is too long");
    const ready: protocol.Event = .{ .ready = .{ .model = options.model, .context = options.context, .load_ms = options.load_ms, .features = .{} } };
    switch (options.scenario) {
        .garbage => try streams.write("Loading CUDA...\n{\"ev\":\"delta\",\"id\":1}\n{\"ev\":\"news\"}\n\xff\xfe\n"),
        .hang => {
            try emit(ready);
            while (true) streams.sleepMs(1000);
        },
        .@"close-output" => {
            try emit(ready);
            streams.closeOutput();
            while (true) streams.sleepMs(1000);
        },
        .flood => {
            try emit(ready);
            var i: u32 = 0;
            while (true) : (i +%= 1) try emit(.{ .prefill = .{ .id = 1, .done = i, .total = 0, .reused = 0 } });
        },
        .@"big-delta" => {
            for (0..big.len / 4) |i| big[i * 4 ..][0..4].* = "\u{1F600}".*;
            try emit(.{ .delta = .{ .id = 0, .channel = .text, .text = &big } });
        },
        else => {},
    }
    server.run() catch |err| {
        std.debug.print("fake_engine: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}
