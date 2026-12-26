//! Runs a text engine through its paces over engine_protocol: turns, state
//! kept between them, sampling, cancel, reasoning, tools, quit. Windows; a
//! Linux engine runs through WSL.
//!
//!   engine_check [--wsl DISTRO|default] [--long WORDS] PROGRAM [ARGS...]
//!
//! One line for each check: PASS, FAIL, or NOTE for what depends on the
//! model. Exit code 0 when nothing failed.
const std = @import("std");
const p = @import("engine_protocol");
const ep = @import("engine_process");
const chat = @import("chat_encode");

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

var engine: ep.Process = undefined;
var failures: u32 = 0;
var last_id: u64 = 0;

const Answer = struct {
    text: [64 << 10]u8,
    text_len: usize,
    reasoning: [64 << 10]u8,
    reasoning_len: usize,
    done: ?p.Done,
    code: [64]u8,
    code_len: usize,
    first_ms: u64,
    /// From the cancel to the end.
    cancel_ms: u64,

    fn said(self: *const Answer) []const u8 {
        return self.text[0..self.text_len];
    }
    fn thought(self: *const Answer) []const u8 {
        return self.reasoning[0..self.reasoning_len];
    }
};
var answers: [4]Answer = undefined;
var parsed: chat.ToolCalls = .{};
var long: [512 << 10]u8 = undefined;

const Cancel = enum { never, reading, writing };

fn result(ok: bool, comptime name: []const u8, comptime format: []const u8, args: anytype) void {
    if (!ok) failures += 1;
    std.debug.print("{s} {s}: " ++ format ++ "\n", .{ if (ok) "PASS" else "FAIL", name } ++ args);
}
fn note(comptime format: []const u8, args: anytype) void {
    std.debug.print("NOTE " ++ format ++ "\n", args);
}

fn next(timeout_ms: u64) !ep.Event {
    const from = GetTickCount64();
    while (GetTickCount64() - from < timeout_ms) {
        const epoch = engine.arrived.epoch.load(.acquire);
        if (engine.poll()) |event| return event;
        engine.arrived.wait(epoch, 200);
    }
    return error.TimedOut;
}

fn run(out: *Answer, request: p.Generate, cancel: Cancel) !void {
    out.text_len = 0;
    out.reasoning_len = 0;
    out.done = null;
    out.code_len = 0;
    out.first_ms = 0;
    out.cancel_ms = 0;
    last_id += 1;
    var with = request;
    with.id = last_id;
    const start = GetTickCount64();
    var cancelled: ?u64 = null;
    var deltas: u32 = 0;
    try engine.send(.{ .generate = with });
    while (true) switch (try next(300_000)) {
        .exited => return error.EngineExited,
        .bad_line => |why| {
            result(false, "protocol", "a bad line: {s}", .{why});
        },
        .engine => |event| {
            const cancel_now = cancelled == null and switch (event) {
                .prefill => cancel == .reading,
                .delta => |delta| now: {
                    if (deltas == 0) out.first_ms = GetTickCount64() - start;
                    deltas += 1;
                    const to: []u8, const len = if (delta.channel == .text) .{ &out.text, &out.text_len } else .{ &out.reasoning, &out.reasoning_len };
                    if (delta.text.len > to.len - len.*) return error.AnswerTooLong;
                    @memcpy(to[len.*..][0..delta.text.len], delta.text);
                    len.* += delta.text.len;
                    break :now cancel == .writing and deltas == 5;
                },
                else => false,
            };
            if (cancel_now) {
                cancelled = GetTickCount64();
                try engine.cancel(last_id);
            }
            switch (event) {
                .done => |done| if (done.id == last_id) {
                    out.done = done;
                    if (cancelled) |from| out.cancel_ms = GetTickCount64() - from;
                    return;
                },
                .failed => |failed| {
                    std.debug.print("     error {s}: {s}\n", .{ failed.code, failed.message });
                    out.code_len = @min(failed.code.len, out.code.len);
                    @memcpy(out.code[0..out.code_len], failed.code[0..out.code_len]);
                    return;
                },
                else => {},
            }
        },
    };
}

/// The call in the form of JSON that most models write (Qwen2.5, Qwen3, Phi,
/// Mistral): an object with a name and arguments. Null when there is none;
/// else the object, and the text in front of its marker.
fn jsonCall(text: []const u8) ?struct { call: []const u8, before: []const u8 } {
    for ([_][]const u8{ "<tool_call>", "[TOOL_CALLS]", "<|tool_call|>" }) |mark| {
        const at = std.mem.indexOf(u8, text, mark) orelse continue;
        const from = std.mem.indexOfScalarPos(u8, text, at, '{') orelse continue;
        var to = from;
        while (std.mem.indexOfScalarPos(u8, text, to, '}')) |end| : (to = end + 1) {
            const call = text[from .. end + 1];
            if (p.validObject(call)) return .{ .call = call, .before = std.mem.trim(u8, text[0..at], " \n") };
        }
    }
    return null;
}

fn numbers(answer: *const Answer) void {
    const done = answer.done orelse return;
    const seconds = @as(f64, @floatFromInt(@max(done.decode_ms, 1))) / 1000;
    note("{t}; {d} read ({d} kept) in {d} ms, {d} written at {d:.1}/s, first after {d} ms", .{ done.reason, done.prompt_tokens, done.reused_tokens, done.prefill_ms, done.output_tokens, @as(f64, @floatFromInt(done.output_tokens)) / seconds, answer.first_ms });
}

fn check() !void {
    const start = GetTickCount64();
    while (true) switch (try next(600_000)) {
        .exited => return error.EngineExited,
        .bad_line => |why| result(false, "protocol", "a bad line: {s}", .{why}),
        .engine => |event| switch (event) {
            .ready => |ready| {
                result(true, "ready", "{s}, context {d}, loaded in {d} ms ({d} here)", .{ ready.model, ready.context, ready.load_ms, GetTickCount64() - start });
                break;
            },
            .failed => |failed| std.debug.print("     error {s}: {s}\n", .{ failed.code, failed.message }),
            else => {},
        },
    };
    const ask = p.Message{ .role = .user, .content = "Name the three primary colours, then one fact about each." };
    const greedy = p.Generate{ .id = 0, .messages = &.{ask}, .max_tokens = 96 };
    const first = &answers[0];
    const other = &answers[1];
    try run(first, greedy, .never);
    numbers(first);
    std.debug.print("     {s}\n", .{first.said()});
    result(first.done != null and first.text_len != 0, "answer", "{d} bytes", .{first.text_len});

    const talk = [_]p.Message{ ask, .{ .role = .assistant, .content = first.said(), .reasoning = first.thought() }, .{ .role = .user, .content = "Which of them did you name first?" } };
    var second = greedy;
    second.messages = &talk;
    try run(other, second, .never);
    numbers(other);
    std.debug.print("     {s}\n", .{other.said()});
    note("the second turn kept {d} tokens (0 is right for Qwen3.5, whose template rewrites history)", .{if (other.done) |done| done.reused_tokens else 0});

    try run(other, greedy, .never);
    result(std.mem.eql(u8, first.said(), other.said()), "repeat", "the same question gives the same answer after a reset", .{});

    var sampled = greedy;
    sampled.sampling = .{ .temperature = 0.8, .top_k = 40, .top_p = 0.95, .min_p = 0.05, .repeat_penalty = 1.05, .seed = 42 };
    try run(other, sampled, .never);
    numbers(other);
    try run(&answers[2], sampled, .never);
    result(other.text_len != 0 and std.mem.eql(u8, other.said(), answers[2].said()), "seed", "the same seed gives the same answer", .{});
    sampled.sampling.seed = 43;
    try run(&answers[2], sampled, .never);
    note("another seed gives {s} answer", .{if (std.mem.eql(u8, other.said(), answers[2].said())) "the same" else "another"});

    var endless = greedy;
    endless.messages = &.{.{ .role = .user, .content = "/long 4000 Write a very long story about a lighthouse." }};
    endless.max_tokens = 1000;
    try run(other, endless, .writing);
    result(other.done != null and other.done.?.reason == .cancelled, "cancel while writing", "{d} ms, {d} tokens", .{ other.cancel_ms, if (other.done) |done| done.output_tokens else 0 });
    const long_talk = [_]p.Message{.{ .role = .user, .content = long[0..long_len] }};
    endless.messages = &long_talk;
    try run(other, endless, .reading);
    result(other.done != null and other.done.?.reason == .cancelled and other.done.?.output_tokens == 0, "cancel while reading", "{d} ms, prompt of {d}", .{ other.cancel_ms, if (other.done) |done| done.prompt_tokens else 0 });
    try run(other, greedy, .never);
    result(std.mem.eql(u8, first.said(), other.said()), "after cancels", "the first answer again", .{});
    endless.max_tokens = 16;
    try run(other, endless, .never);
    numbers(other);

    var wrong = greedy;
    wrong.sampling.top_p = 0;
    try run(other, wrong, .never);
    result(std.mem.eql(u8, other.code[0..other.code_len], "invalid_sampling"), "refusal", "top_p 0", .{});

    var thinking = greedy;
    thinking.thinking = true;
    thinking.max_tokens = 600;
    try run(other, thinking, .never);
    numbers(other);
    result(other.reasoning_len != 0, "reasoning", "{d} bytes, then {d} of text", .{ other.reasoning_len, other.text_len });

    const tools = "[{\"type\":\"function\",\"function\":{\"name\":\"get_weather\",\"description\":\"Weather in a city\",\"parameters\":{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}}}]";
    const wants = p.Message{ .role = .user, .content = if (fake) "/tool" else "What is the weather in Haifa? Use the tool." };
    try run(other, .{ .id = 0, .messages = &.{wants}, .max_tokens = 200, .tools = tools }, .never);
    std.debug.print("     {s}\n", .{other.said()});
    var calls: [8 << 10]u8 = undefined;
    var raw: []const u8 = "";
    var before: []const u8 = "";
    if (jsonCall(other.said())) |found| {
        const good = std.mem.indexOf(u8, found.call, "\"get_weather\"") != null and std.mem.indexOf(u8, found.call, "\"arguments\"") != null and std.mem.indexOf(u8, found.call, "Haifa") != null;
        result(good, "tool call", "as JSON", .{});
        if (good) raw = try std.fmt.bufPrint(&calls, "[{{\"id\":\"call00000\",\"type\":\"function\",\"function\":{s}}}]", .{found.call});
        before = found.before;
    } else {
        parsed.parse(other.said()) catch |err| result(false, "tool call", "{t}", .{err});
        const good = parsed.call_count == 1 and std.mem.eql(u8, parsed.calls[0].name, "get_weather");
        result(good, "tool call", "{d} calls", .{parsed.call_count});
        if (good) raw = try parsed.writeMessageCalls(tools, "call_", &calls);
        before = parsed.content;
    }
    if (raw.len != 0) {
        const id = if (std.mem.indexOf(u8, raw, "call00000") != null) "call00000" else "call_0";
        const back = [_]p.Message{ wants, .{ .role = .assistant, .content = before, .reasoning = other.thought(), .tool_calls = raw }, .{ .role = .tool, .tool_call_id = id, .content = "31 degrees, clear" } };
        try run(&answers[2], .{ .id = 0, .messages = &back, .max_tokens = 100, .tools = tools }, .never);
        numbers(&answers[2]);
        std.debug.print("     {s}\n", .{answers[2].said()});
        result(answers[2].done != null and answers[2].done.?.reused_tokens != 0, "tool result", "the state is kept", .{});
    }

    try engine.quit();
    while (true) switch (try next(30_000)) {
        .exited => |exit| {
            result(exit.how == .finished, "quit", "{t}, code {d}", .{ exit.how, exit.code });
            return;
        },
        else => {},
    };
}

var fake = false;
var long_len: usize = 0;

pub fn main(init: std.process.Init) !u8 {
    var texts: [16 << 10]u8 = undefined;
    var used: usize = 0;
    var list: [128][]const u8 = undefined;
    var count: usize = 0;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (count == list.len or arg.len > texts.len - used) return error.TooManyArguments;
        @memcpy(texts[used..][0..arg.len], arg);
        list[count] = texts[used..][0..arg.len];
        used += arg.len;
        count += 1;
    }
    var rest: []const []const u8 = list[0..count];
    var wsl: ?ep.Wsl = null;
    var words: usize = 1500;
    while (rest.len >= 2 and std.mem.startsWith(u8, rest[0], "--")) : (rest = rest[2..]) {
        if (std.mem.eql(u8, rest[0], "--wsl")) {
            wsl = .{ .distribution = if (std.mem.eql(u8, rest[1], "default")) null else rest[1] };
        } else if (std.mem.eql(u8, rest[0], "--long")) {
            words = try std.fmt.parseInt(usize, rest[1], 10);
        } else break;
    }
    if (rest.len == 0) {
        std.debug.print("usage: engine_check [--wsl DISTRO|default] [--long WORDS] PROGRAM [ARGS...]\n", .{});
        return 2;
    }
    fake = std.mem.indexOf(u8, rest[0], "fake_engine") != null;
    for (0..words) |i| {
        const word = try std.fmt.bufPrint(long[long_len..], "{s}{d} ", .{ ([_][]const u8{ "stone ", "river ", "light ", "seven " })[i % 4], i % 97 });
        long_len += word.len;
    }
    engine.init();
    try engine.start(.{ .program = rest[0], .args = rest[1..], .wsl = wsl });
    check() catch |err| {
        result(false, "check", "{t}", .{err});
    };
    engine.stop(3000);
    if (failures != 0) {
        var tail: [4096]u8 = undefined;
        std.debug.print("---- the end of the engine's log\n{s}\n", .{engine.errorTail(&tail)});
    }
    std.debug.print("{d} failed\n", .{failures});
    return if (failures == 0) 0 else 1;
}
