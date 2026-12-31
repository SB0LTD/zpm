//! A text engine without a model, for testing an app against
//! engine_protocol: scripted answers, delays, errors and crashes. The
//! serving loop is the one the real engines use; a token here is one byte.
//!
//!   fake_engine [--scenario NAME] [--model NAME] [--context N]
//!               [--load-ms N] [--token-ms N] [--prefill-ms N] [--vision 0]
//!               [--tools 0] [--forms 0|1|2] [--calls tags|json]
//!               [--checkpoints N] [--hearing 0|1] [--cards N]
//!               [--each-layer 0|1] [--look 0|1|2]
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
//!   /whole TEXT     the same; asked to go on in it ("Continue your last reply"),
//!                   it goes on where the answer before stopped
//!   /blocks TEXT    the same, as a diffusion model that fills in some words
//!                   at a time over 4 steps
//!   /tool           a call of the first tool offered; as Qwen3.5 writes it,
//!                   or with --calls json as decoder_engine hands on those of
//!                   every other family
//!   /steps A        A, B and so on, divided by lines of three hyphens, as
//!   ---             the raw output of the answers that follow: one for each
//!   B               turn of a reply with tools, then as usual
//!   /no-notes       anywhere in the chat: what is written when notes are
//!                   asked for is none
//!   /form           whether the calls of tools are held to their forms
//!   /error          the engine fails while it answers, and goes on
//!   /crash          the engine faults while it answers
//!   /exit N         the engine ends with that code while it answers
//!
//! When the studio asks for notes of a chat that became long, the answer names
//! the message before that, and what was to be kept in any case. After notes
//! within a reply /steps goes on with its last answer.
//!
//! Pictures are opened as a real engine would, by their headers alone: with
//! some in the last user message, the plain answer begins with a line for
//! each, "Picture 1: PNG, 640 x 480.", and a file that is missing or no
//! picture is refused with the real codes. --vision 0 plays an engine that
//! has no eyes, --tools 0 one whose model can not use tools.
//!
//! --hearing 1 plays an engine that takes recordings: with some in the last user
//! message the plain answer has a line for each, "Recording 1: 2.5 seconds.".
//!
//! A request with a form gets the smallest JSON that fits it instead of the
//! message back; what /say and /steps ask for is said as it is. As the real
//! engine does, it refuses a form with "format" or "uniqueItems" in it, and
//! tools whose own forms have them. --forms 0 plays an engine that knows no
//! forms, --forms 2 one that can not keep to those of the tools.
//!
//! --cards N plays an engine that has put a model of 32 layers on so many
//! graphics cards (up to 2) and says so; with --each-layer 1 each has a piece
//! of every layer, or, when there is one, the engine says why not.
//!
//! --look 1 plays an engine that reports what happens inside its model: 40
//! layers of 256 experts, with numbers made from the word and the layer, the
//! same each time. They mean nothing; they are for testing a view of them.
//! 2 plays one with an ordinary model: 20 layers that all look back, with no
//! experts, the first five on the processor.
//!
//! --checkpoints N saves so many states, as an engine whose model can not cut
//! back what it has read; N is 0 without it, and then an edited message makes
//! it read everything again.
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
    /// To open recordings with; null: no ears. Milliseconds of those in the
    /// last user message.
    ears: ?std.Io = null,
    heard: [protocol.max_sounds]u64 = undefined,
    heard_count: usize = 0,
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
    /// 0: knows no forms; 2: not those of tools.
    forms: u32 = 1,
    /// Calls as JSON instead of tags.
    json_calls: bool = false,
    /// Of the request at work.
    form: [64 << 10]u8 = undefined,
    form_len: usize = 0,
    tool_forms: bool = false,
    refusal: [160]u8 = undefined,
    logit: [vocabulary]f32 = undefined,
    resets: usize = 0,
    /// Saved states: how much was read then, and a hash of it.
    saved: [256]struct { len: usize, key: u64 } = undefined,
    saved_room: usize = 0,
    /// On how many graphics cards it says it is.
    cards: usize = 0,
    each_layer: bool = false,
    /// For tests: slots from here on have no memory.
    saved_memory: usize = 256,
    returns: usize = 0,
    /// Whether it reports the work inside the model, and what was asked for.
    looks: bool = false,
    ordinary: bool = false,
    wanted: ?serve.Ask = null,
    /// The last pass: its words and how many of them were read for good.
    pass: struct { tokens: [2]u32 = undefined, rows: u32 = 0, block: u32 = 0 } = .{},
    look_text: [16 << 10]u8 = undefined,
    guesses: [3]serve.Looked.Guess = undefined,
    back: [made.layers / 4 * made.most_back]serve.Looked.Earlier = undefined,
    /// Where the last pass began.
    back_from: usize = 0,
    /// Of the request at work.
    id: u64 = 0,
    /// Where in the script the text of /blocks begins.
    blocks_from: ?usize = null,
    pub const mark_step = 4;

    const im_end = 257;
    /// Bytes of a block, and the steps that fill it.
    const block_size = 40;
    const block_steps = 4;
    const Seen = struct { key: u64 = 0, png: bool = false, width: u32 = 0, height: u32 = 0 };

    pub fn sees(self: *const Backend) bool {
        return self.io != null;
    }

    pub fn hears(self: *const Backend) bool {
        return self.ears != null;
    }
    /// The length of the WAVE file with this head.
    fn lengthOf(head: *const [44]u8) ?u64 {
        if (!std.mem.startsWith(u8, head, "RIFF") or !std.mem.eql(u8, head[8..16], "WAVEfmt ") or !std.mem.eql(u8, head[36..40], "data")) return null;
        const each = std.mem.readInt(u32, head[28..32], .little);
        return if (each == 0) null else @as(u64, std.mem.readInt(u32, head[40..44], .little)) * 1000 / each;
    }
    fn hear(self: *Backend, request: *const protocol.Generate) ?[]const u8 {
        self.heard_count = 0;
        for (request.messages) |*message| {
            if (message.role == .user) self.heard_count = 0;
            for (message.sounds) |*one| {
                var head: [44]u8 = @splat(0);
                switch (one.source) {
                    .path => |path| {
                        const file = std.Io.Dir.cwd().openFile(self.ears.?, path, .{}) catch return "a recording cannot be read";
                        defer file.close(self.ears.?);
                        _ = file.readPositionalAll(self.ears.?, &head, 0) catch return "a recording cannot be read";
                    },
                    .data => return "the test engine takes recordings as files only",
                }
                self.heard[self.heard_count] = lengthOf(&head) orelse return "a recording is not a WAVE file";
                self.heard_count += 1;
            }
        }
        return null;
    }

    pub fn holdsForms(self: *const Backend) bool {
        return self.forms != 0;
    }
    pub fn asked(self: *Backend, request: *const protocol.Generate) ?[]const u8 {
        self.id = request.id;
        self.form_len = 0;
        self.tool_forms = false;
        if (self.hears()) if (self.hear(request)) |why| return why;
        // (it does not know these fields then)
        if (self.forms == 0) return null;
        if (request.form.len > self.form.len) return "this form can not be kept to: it is too large";
        for ([_][]const u8{ "$dynamicRef", "uniqueItems" }) |word| if (Json.has(request.form, word)) return std.fmt.bufPrint(&self.refusal, "this form can not be kept to: \"{s}\" is not done here", .{word}) catch unreachable;
        if (request.tool_forms) {
            var tools: Json.Items = .{ .raw = request.tools };
            while (tools.next()) |tool| {
                const inner = Json.get(tool, "function") orelse tool;
                const name = Json.get(inner, "name") orelse "\"\"";
                const why: []const u8 = if (self.forms == 2) "$dynamicRef" else for ([_][]const u8{ "$dynamicRef", "uniqueItems" }) |word| {
                    if (Json.has(Json.get(inner, "parameters") orelse "", word)) break word;
                } else continue;
                return std.fmt.bufPrint(&self.refusal, "the parameters of the tool {s} can not be kept to: \"{s}\" is not done here", .{ name[0..@min(name.len, 60)], why }) catch unreachable;
            }
        }
        @memcpy(self.form[0..request.form.len], request.form);
        self.form_len = request.form.len;
        self.tool_forms = request.tool_forms;
        return null;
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
        return .{ picture_token | (@as(u32, @intCast(at)) << 1), 2 };
    }

    pub fn reset(self: *Backend) !void {
        self.len = 0;
        self.resets += 1;
    }

    pub fn describe(self: *const Backend, ready: *protocol.Ready) void {
        if (self.looks) ready.look = if (self.ordinary) made.ordinary else made.layout;
        if (self.cards == 0) return;
        ready.layers = 32;
        ready.card_layers = 32;
        const all = [_]protocol.Ready.OneCard{ .{ .name = "Best graphics card", .layers = 22, .mb = .{ .weights = 2200, .cache = 220, .work = 100 } }, .{ .name = "Test graphics card", .layers = 10, .mb = .{ .weights = 1000, .cache = 100, .work = 110 } } };
        for (all[0..@min(self.cards, all.len)]) |x| {
            ready.card_mb.weights += x.mb.weights;
            ready.card_mb.cache += x.mb.cache;
            ready.card_mb.work += x.mb.work;
            var one = x;
            if (self.each_layer) one.layers = ready.layers;
            if (self.cards > 1) _ = ready.cards.add(one);
        }
        ready.each_layer = self.each_layer and self.cards > 1;
        if (self.each_layer and self.cards == 1) _ = ready.notes.add(.{ .code = "layers_not_split", .value = .{ .number = 1 }, .reason = "with one graphics card there is nothing to split" });
        ready.card = all[0].name;
    }
    pub fn marks(self: *const Backend) usize {
        return self.saved_room;
    }
    pub fn mark(self: *Backend, slot: usize) !bool {
        if (self.len % mark_step != 0) return error.WrongPlace;
        if (slot >= self.saved_memory) return false;
        self.saved[slot] = .{ .len = self.len, .key = std.hash.Wyhash.hash(0, self.history[0..self.len]) };
        return true;
    }
    pub fn goBack(self: *Backend, slot: usize) !void {
        const to = self.saved[slot];
        // What stands before it must be as it was.
        if (std.hash.Wyhash.hash(0, self.history[0..to.len]) != to.key) return error.WrongState;
        self.len = to.len;
        self.returns += 1;
    }
    pub fn markBytes(_: *const Backend) usize {
        return 50 << 20;
    }

    pub fn prefill(self: *Backend, rest: []const u32, control: serve.Control) !serve.Chunk {
        const n = @min(rest.len, 256);
        self.back_from = self.len;
        for (rest[0..n]) |token| try self.see(token);
        self.pass = .{ .rows = 1, .block = @intCast(n) };
        self.pass.tokens[0] = rest[n - 1];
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
        self.pass = .{ .rows = 1 };
        self.back_from = self.len;
        self.pass.tokens[0] = history[self.len];
        try self.see(history[self.len]);
        var step: serve.Step = .{ .next = try self.next() };
        // Ahead by one now and then, as a drafting engine is.
        if (greedy and left >= 1 and self.at % 3 == 0 and step.next < 128) {
            step.accepted[0] = step.next;
            step.count = 1;
            try self.see(step.next);
            self.pass.tokens[1] = step.next;
            self.pass.rows = 2;
            step.next = try self.next();
        } else if (greedy and left >= 1 and self.at % 3 == 2) {
            // A guess that was wrong.
            self.pass.tokens[1] = 'x';
            self.pass.rows = 2;
        }
        return step;
    }

    /// The made-up model of --look.
    const made = struct {
        const layers = 40;
        const experts = 256;
        const active = 8;
        const lanes = 4;
        const columns = layers + 2;
        const most_back = 8;
        const parts = 32;
        const layout: protocol.Layout = .{
            .columns = ("rrra" ** (layers / 4)) ++ "gh",
            .ops = "lookup,mix_in,remember,mix_again,pick,fetch,experts,word",
            .experts = experts,
            .active = active,
            .streams = lanes,
            .looks = most_back,
            .parts = parts,
        };
        const few = 20;
        const named = 4;
        const own = 5;
        const ordinary: protocol.Layout = .{
            .columns = ("a" ** few) ++ "h",
            .ops = "look_back,work,word",
            .streams = 1,
            .looks = named,
            .parts = parts,
            .shared = false,
            .processor = own,
        };
        fn scores(token: u32, layer: usize) [experts]f32 {
            var random = std.Random.DefaultPrng.init((@as(u64, token) << 8) | layer);
            var out: [experts]f32 = undefined;
            for (&out) |*x| x.* = random.random().float(f32) * 8 - 4;
            return out;
        }
    };

    pub fn look(self: *Backend, wanted: ?serve.Ask) void {
        self.wanted = wanted;
    }

    /// The model of --look 2.
    fn lookedPlain(self: *Backend, i: usize, token: u32, layer: ?u32) serve.Looked {
        var times: [(made.few + 1) * 3]u32 = @splat(0);
        var us: [2]u32 = .{ 0, 0 };
        for (0..made.few) |l| {
            const slow: u32 = if (l < made.own) 6 else 1;
            times[l * 3 ..][0..2].* = .{ slow * @as(u32, @intCast(30 + (token + l * 7) % 9)), slow * 45 };
            us[@intFromBool(l < made.own)] += times[l * 3] + times[l * 3 + 1];
        }
        times[times.len - 1] = 150;
        const out = &self.look_text;
        var used: usize = 0;
        self.guesses = .{ .{ .token = self.last, .share = 0.62 }, .{ .token = 'e', .share = 0.21 }, .{ .token = 0xc3, .share = 0.05 } };
        var seen: protocol.Seen = .{
            .id = 0,
            .pass = 0,
            .at = @intCast(i),
            .read = @max(1, self.pass.block),
            .row = @intCast(i),
            .rows = self.pass.rows,
            .us = us[0] + 150 + 20,
            .other_us = 20,
            .processor_us = us[1],
            .times = protocol.writeNumbers(out, &used, &times),
        };
        if (self.pass.block > 1) return .{ .seen = seen };
        var strength: [made.few]f32 = undefined;
        for (&strength, 0..) |*x, l| x.* = @floatFromInt(1 + l * 2 + token % 5);
        seen.strength = protocol.writeNumbers(out, &used, &strength);
        const len = self.back_from + i + 1;
        var spread: [made.few * made.parts]u32 = @splat(0);
        for (0..made.few) |l| for ([made.named]f32{ 0.5, 0.25, 0.15, 0.1 }, 0..) |share, k| {
            const at = if (k == l % 3) 0 else if (k == (l + 1) % 3) len - 1 else (token * 7 + l * 31 + k * 17) % len;
            self.back[l * made.named + k] = .{ .at = @intCast(at), .share = share };
            spread[l * made.parts + protocol.partOf(at, len, made.parts)] += @intFromFloat(@round(share * 1000));
        };
        seen.spread = protocol.writeNumbers(out, &used, &spread);
        if (layer) |l| if (l < made.few) {
            var values: [144]f32 = undefined;
            for (&values, 0..) |*x, k| x.* = @floatFromInt((k * k + token + l) % 97);
            seen.layer = l;
            seen.values = protocol.writeNumbers(out, &used, &values);
        };
        return .{ .seen = seen, .token = if (self.pass.block > 0) null else token, .next = if (i + 1 == self.pass.rows) &self.guesses else &.{}, .back = self.back[0 .. made.few * made.named] };
    }
    pub fn looked(self: *Backend, i: usize) ?serve.Looked {
        const wanted = self.wanted orelse return null;
        if (!self.looks or i >= self.pass.rows) return null;
        const token = self.pass.tokens[i];
        if (self.ordinary) return self.lookedPlain(i, token, wanted.layer);
        var times: [made.columns * 8]u32 = @splat(0);
        var chosen: [made.layers * made.active]u32 = undefined;
        var shares: [made.layers * (made.active + 1)]u32 = undefined;
        var fetched: [made.layers]u32 = @splat(0);
        var strength: [made.layers * made.lanes]f32 = undefined;
        var us: u32 = 60;
        for (0..made.layers) |layer| {
            var left = made.scores(token, layer);
            var top: [made.active]f32 = undefined;
            var sum: f32 = 0;
            for (&top, 0..) |*share, k| {
                const best = std.mem.indexOfMax(f32, &left);
                chosen[layer * made.active + k] = @intCast(best);
                share.* = @exp(left[best]);
                sum += share.*;
                left[best] = -100;
                if ((best + token) % 11 == 0) fetched[layer] |= @as(u32, 1) << @intCast(k);
            }
            for (top, 0..) |share, k| shares[layer * (made.active + 1) + k] = @intFromFloat(@round(share / sum * 1000));
            shares[layer * (made.active + 1) + made.active] = @intCast((token * 7 + layer * 13) % 1000);
            for (0..made.lanes) |k| strength[layer * made.lanes + k] = @floatFromInt(1 + (layer * (k + 1) + token) % 50);
            const time = times[layer * 8 ..][0..8];
            time.* = .{ if (layer == 1) 30 else 0, 12, if (layer % 4 == 3) 70 else 40, 12, 9, 25 * @as(u32, @popCount(fetched[layer])), 90, 0 };
        }
        // Words of one pass share its times.
        for (made.layers..made.columns) |column| times[column * 8 ..][0..8].* = if (column == made.layers) .{ 0, 12, 40, 12, 9, 0, 90, 60 } else .{ 0, 12, 0, 0, 0, 0, 0, 200 };
        for (times) |time| us += time;
        var used: usize = 0;
        const out = &self.look_text;
        self.guesses = .{ .{ .token = self.last, .share = 0.62 }, .{ .token = 'e', .share = 0.21 }, .{ .token = 0xc3, .share = 0.05 } };
        const last = i + 1 == self.pass.rows;
        var seen: protocol.Seen = .{
            .id = 0,
            .pass = 0,
            .at = @intCast(i),
            .read = @max(1, self.pass.block),
            .row = @intCast(i),
            .rows = self.pass.rows,
            .us = us,
            .other_us = 60,
            .times = protocol.writeNumbers(out, &used, &times),
        };
        // As the real one: of words read together only the times.
        if (self.pass.block > 1) return .{ .seen = seen };
        seen.experts = protocol.writeNumbers(out, &used, &chosen);
        seen.shares = protocol.writeNumbers(out, &used, &shares);
        seen.fetched = protocol.writeNumbers(out, &used, &fetched);
        seen.strength = protocol.writeNumbers(out, &used, &strength);
        // Each layer that looks back does so at words of its own.
        const len = self.back_from + i + 1;
        var spread: [made.layers / 4 * made.parts]u32 = @splat(0);
        for (0..made.layers / 4) |n| {
            var left: f32 = 1;
            for (0..made.most_back) |k| {
                const share = if (k == 0) 0.3 + 0.05 * @as(f32, @floatFromInt(n % 5)) else left / 3;
                left -= share;
                // The first, this one, and some between.
                const at = if (k == n % 3) 0 else if (k == (n + 1) % 3) len - 1 else (token * 7 + n * 31 + k * 17) % len;
                self.back[n * made.most_back + k] = .{ .at = @intCast(at), .share = share };
                spread[n * made.parts + protocol.partOf(at, len, made.parts)] += @intFromFloat(@round(share * 1000));
            }
        }
        seen.spread = protocol.writeNumbers(out, &used, &spread);
        if (wanted.layer) |layer| if (layer < made.layers) {
            var values: [made.lanes * 64]f32 = undefined;
            for (&values, 0..) |*x, k| x.* = @floatFromInt((k * k + token + layer) % 97);
            seen.layer = layer;
            const all = made.scores(token, layer);
            seen.scores = protocol.writeNumbers(out, &used, &all);
            seen.values = protocol.writeNumbers(out, &used, &values);
        };
        return .{ .seen = seen, .token = if (self.pass.block > 0) null else token, .next = if (last) &self.guesses else &.{}, .back = &self.back };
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
            (if (token & 1 == 0) 0xf5 else @intCast('A' + ((token >> 1) & 63)))
        else if (token < 256)
            @intCast(token)
        else if (token >= vision_start) @intCast(token - vision_start + 0xf6) else @intCast(token - 256 + 0xf8);
        self.len += 1;
    }

    fn next(self: *Backend) !u32 {
        if (self.blocks_from) |from| if (self.at >= from and self.at < self.script_len and (self.at - from) % block_size == 0) try self.showBlock();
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

    /// Plays the steps in which a diffusion model fills in the next words.
    fn showBlock(self: *Backend) !void {
        const host = self.host orelse return;
        const words = self.script[self.at..@min(self.script_len, self.at + block_size)];
        for (1..block_steps + 1) |step| {
            var shown: [4 * block_size]u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, words, ' ');
            var k: usize = 0;
            while (it.next()) |word| : (k += 1) {
                const part = if ((k * 3) % block_steps < step) word else "\u{b7}";
                if (k > 0) {
                    shown[n] = ' ';
                    n += 1;
                }
                @memcpy(shown[n..][0..part.len], part);
                n += part.len;
            }
            var room: [1024]u8 = undefined;
            try host.write(try protocol.writeEvent(&room, .{ .block = .{ .id = self.id, .channel = .text, .text = shown[0..n], .step = @intCast(step), .steps = block_steps } }));
            host.sleepMs(10 * self.token_ms);
        }
    }

    /// Choose the answer to what was read.
    fn write(self: *Backend) void {
        self.at = 0;
        self.script_len = 0;
        self.long = 0;
        self.plain = self.script.len;
        self.end = .stop;
        self.blocks_from = null;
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
        if (std.mem.startsWith(u8, message, note_request)) return self.notes(seen[0..from -| open.len], message);
        if (std.mem.startsWith(u8, message, "Continue your last reply")) if (goneOn(seen)) |text| return self.say(text);
        if (toolStep(seen)) |text| return self.say(text);
        if (std.mem.startsWith(u8, message, "/long")) {
            self.long = self.script_len + count;
        } else if (std.mem.startsWith(u8, message, "/say ") or std.mem.startsWith(u8, message, "/whole ")) {
            self.say(argument);
        } else if (std.mem.startsWith(u8, message, "/blocks ")) {
            self.blocks_from = self.script_len;
            self.say(argument);
        } else if (std.mem.eql(u8, message, "Where is which text in this picture?")) {
            // Two signs, in thousandths of the picture: left, top, right, bottom.
            self.say("100,100,900,300|Good morning\n100,560,900,760|The harbour is closed today");
        } else if (std.mem.eql(u8, message, "/tool")) {
            const key = "\"name\": \"";
            const name = if (std.mem.indexOf(u8, seen, key)) |at| at + key.len else null;
            self.say(if (self.json_calls) "I will look.\n\n<tool_call>{\"name\":\"" else "I will look.\n\n<tool_call>\n<function=");
            self.say(if (name) |at| seen[at .. std.mem.indexOfScalarPos(u8, seen, at, '"') orelse at] else "none");
            // (values whose types the schema does not have to say)
            self.say(if (self.json_calls) "\",\"arguments\":{\"query\":\"7\",\"count\":2,\"list\":[true,null]}}</tool_call>" else ">\n<parameter=query>\nsig\n</parameter>\n</function>\n</tool_call>");
        } else if (self.form_len != 0) {
            const form = self.form[0..self.form_len];
            self.fit(form, form, 0);
        } else if (std.mem.eql(u8, message, "/form")) {
            self.say(if (self.tool_forms) "Calls are held to the forms of their tools." else "Calls are free.");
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
            for (self.heard[0..self.heard_count], 1..) |ms, number| {
                var text: [96]u8 = undefined;
                self.say(std.fmt.bufPrint(&text, "Recording {d}: {d}.{d} seconds.\n", .{ number, ms / 1000, (ms % 1000) / 100 }) catch unreachable);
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

    /// The smallest value that fits `schema`, a part of `top`.
    fn fit(self: *Backend, schema: []const u8, top: []const u8, deep: usize) void {
        if (deep > 12) return self.say("null");
        const get = Json.get;
        if (get(schema, "$ref")) |to| {
            const head = "\"#/$defs/";
            if (!std.mem.startsWith(u8, to, head)) return self.say("null");
            const part = get(get(top, "$defs") orelse "", to[head.len .. to.len - 1]) orelse return self.say("null");
            return self.fit(part, top, deep + 1);
        }
        if (get(schema, "const")) |only| return self.say(only);
        for ([_][]const u8{ "enum", "anyOf", "oneOf", "allOf" }) |name| if (get(schema, name)) |list| {
            var it: Json.Items = .{ .raw = list };
            const first = it.next() orelse return self.say("null");
            return if (name[0] == 'e') self.say(first) else self.fit(first, top, deep + 1);
        };
        var kind = get(schema, "type") orelse if (get(schema, "properties") != null) "\"object\"" else if (get(schema, "items") != null) "\"array\"" else "\"string\"";
        if (kind[0] == '[') {
            var it: Json.Items = .{ .raw = kind };
            kind = it.next() orelse "\"null\"";
        }
        const number = struct {
            fn of(raw: ?[]const u8, usual: usize) usize {
                return std.fmt.parseInt(usize, raw orelse return usual, 10) catch usual;
            }
        }.of;
        const Kind = enum { json_object, object, array, string, integer, number, boolean };
        switch (std.meta.stringToEnum(Kind, std.mem.trim(u8, kind, "\"")) orelse return self.say("null")) {
            .json_object => self.say("{\"answer\":\"yes\"}"),
            .object => {
                self.say("{");
                var it: Json.Items = .{ .raw = get(schema, "properties") orelse "{}" };
                var some = false;
                while (it.next()) |name| {
                    const value = it.next() orelse break;
                    if (some) self.say(",");
                    some = true;
                    self.say(name);
                    self.say(":");
                    self.fit(value, top, deep + 1);
                }
                self.say("}");
            },
            .array => {
                self.say("[");
                const n = @min(@max(1, number(get(schema, "minItems"), 1)), number(get(schema, "maxItems"), 64));
                for (0..n) |i| {
                    if (i != 0) self.say(",");
                    self.fit(get(schema, "items") orelse "{}", top, deep + 1);
                }
                self.say("]");
            },
            .string => {
                const n = @min(@max(4, number(get(schema, "minLength"), 0)), number(get(schema, "maxLength"), 1000));
                self.say("\"");
                self.say("text"[0..@min(4, n)]);
                for (4..@max(4, n)) |_| self.say("x");
                self.say("\"");
            },
            .integer, .number => self.say(get(schema, "minimum") orelse "1"),
            .boolean => self.say("true"),
        }
    }

    const note_request = "This conversation has become too long to keep whole.";
    fn notes(self: *Backend, before: []const u8, request: []const u8) void {
        if (std.mem.indexOf(u8, before, "/no-notes") != null) return self.say("I am sorry.");
        const open = "\xf8user\n";
        const from = if (std.mem.lastIndexOf(u8, before, open)) |at| at + open.len else before.len;
        const to = std.mem.indexOfScalarPos(u8, before, from, 0xf9) orelse before.len;
        self.say("1. The task: ");
        // (words only: a call in it would be one here)
        for (before[from..@min(to, from + 300)]) |c| {
            const one: [1]u8 = .{if (std.ascii.isAlphanumeric(c) or c == '_') c else ' '};
            self.say(&one);
        }
        self.say("\n2. Nothing was decided.\n5. These are notes of the engine that stands in for a model, and the work goes on from here.");
        const kept = "kept in any case: ";
        if (std.mem.indexOf(u8, request, kept)) |at| {
            self.say("\nKept as asked: ");
            self.say(request[at + kept.len ..]);
        }
    }

    /// What is missing of the newest /whole, when nothing was scripted since.
    fn goneOn(seen: []const u8) ?[]const u8 {
        const from = (std.mem.lastIndexOf(u8, seen, "\xf8user\n/whole ") orelse return null) + "\xf8user\n/whole ".len;
        if (std.mem.lastIndexOf(u8, seen, "\xf8user\n/steps ")) |at| if (at > from) return null;
        const to = std.mem.indexOfScalarPos(u8, seen, from, 0xf9) orelse return null;
        const open = "\xf8assistant\n";
        const answer = (std.mem.indexOfPos(u8, seen, to, open) orelse return null) + open.len;
        var said = seen[answer .. std.mem.indexOfScalarPos(u8, seen, answer, 0xf9) orelse return null];
        if (std.mem.lastIndexOf(u8, said, "\xfb")) |at| said = said[at + 1 ..];
        // (blanks at the end of an answer may be lost on the way)
        var n: usize = 0;
        for (said) |byte| n += @intFromBool(byte > ' ');
        const text = seen[from..to];
        var at: usize = 0;
        while (n > 0 and at < text.len) : (at += 1) n -= @intFromBool(text[at] > ' ');
        return text[at..];
    }

    /// The piece of the newest /steps whose turn it is.
    fn toolStep(seen: []const u8) ?[]const u8 {
        const open = "\xf8user\n/steps ";
        const from = (std.mem.lastIndexOf(u8, seen, open) orelse return null) + open.len;
        const to = std.mem.indexOfScalarPos(u8, seen, from, 0xf9) orelse seen.len;
        // With notes in it the earlier turns are gone, and nobody can count.
        if (std.mem.indexOf(u8, seen[from..to], "\n\n[The first part of your work on this was left out")) |end| {
            var last: []const u8 = "";
            var all = std.mem.splitSequence(u8, seen[from..][0..end], "\n---\n");
            while (all.next()) |piece| last = piece;
            return last;
        }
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

/// Looks into JSON that the protocol has found to be whole.
const Json = struct {
    /// Where the value that begins at `from` ends.
    fn end(s: []const u8, from: usize) usize {
        var depth: usize = 0;
        var i = from;
        while (i < s.len) switch (s[i]) {
            '"' => {
                i += 1;
                while (i < s.len and s[i] != '"') i += if (s[i] == '\\') 2 else 1;
                i = @min(i + 1, s.len);
                if (depth == 0) return i;
            },
            '{', '[' => {
                depth += 1;
                i += 1;
            },
            '}', ']' => {
                if (depth == 0) return i;
                depth -= 1;
                i += 1;
                if (depth == 0) return i;
            },
            ',', ' ', '\t', '\r', '\n' => {
                if (depth == 0) return i;
                i += 1;
            },
            else => i += 1,
        };
        return i;
    }
    /// The values of a list; of an object, its names and values in turn.
    const Items = struct {
        raw: []const u8,
        at: usize = 1,

        fn next(it: *Items) ?[]const u8 {
            while (it.at < it.raw.len and std.mem.indexOfScalar(u8, " \t\r\n,:", it.raw[it.at]) != null) it.at += 1;
            if (it.at >= it.raw.len or it.raw[it.at] == ']' or it.raw[it.at] == '}') return null;
            const from = it.at;
            it.at = end(it.raw, from);
            return it.raw[from..it.at];
        }
    };
    fn get(object: []const u8, name: []const u8) ?[]const u8 {
        if (object.len == 0 or object[0] != '{') return null;
        var it: Items = .{ .raw = object };
        while (it.next()) |key| {
            const value = it.next() orelse return null;
            if (key.len == name.len + 2 and std.mem.eql(u8, key[1 .. key.len - 1], name)) return value;
        }
        return null;
    }
    /// A rule of this name anywhere in a schema. (A property may have such a
    /// name too: its value is an object.)
    fn has(schema: []const u8, name: []const u8) bool {
        if (schema.len == 0 or (schema[0] != '{' and schema[0] != '[')) return false;
        var it: Items = .{ .raw = schema };
        while (it.next()) |x| {
            const value = if (schema[0] == '{') it.next() orelse return false else x;
            if (schema[0] == '{' and std.mem.eql(u8, x[1 .. x.len - 1], name) and value[0] != '{' and !std.mem.eql(u8, value, "false")) return true;
            if (has(value, name)) return true;
        }
        return false;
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
    hearing: bool = false,
    tools: bool = true,
    forms: u32 = 1,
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
        const Option = enum { @"--scenario", @"--model", @"--context", @"--load-ms", @"--token-ms", @"--prefill-ms", @"--vision", @"--tools", @"--forms", @"--calls", @"--checkpoints", @"--hearing", @"--cards", @"--each-layer", @"--look", @"--show-template", @"--check-template" };
        const number = std.fmt.parseInt(u32, value, 10) catch null;
        switch (std.meta.stringToEnum(Option, name) orelse wrong("unknown option")) {
            .@"--scenario" => options.scenario = std.meta.stringToEnum(Scenario, value) orelse wrong("unknown scenario"),
            .@"--model" => options.model = value,
            .@"--context" => options.context = number orelse wrong("--context takes a number"),
            .@"--load-ms" => options.load_ms = number orelse wrong("--load-ms takes a number"),
            .@"--token-ms" => backend.token_ms = number orelse wrong("--token-ms takes a number"),
            .@"--vision" => options.vision = (number orelse wrong("--vision takes 0 or 1")) != 0,
            .@"--tools" => options.tools = (number orelse wrong("--tools takes 0 or 1")) != 0,
            .@"--forms" => options.forms = number orelse wrong("--forms takes 0, 1 or 2"),
            .@"--calls" => backend.json_calls = if (std.mem.eql(u8, value, "json")) true else if (std.mem.eql(u8, value, "tags")) false else wrong("--calls takes tags or json"),
            .@"--checkpoints" => backend.saved_room = number orelse wrong("--checkpoints takes a number"),
            .@"--hearing" => options.hearing = (number orelse wrong("--hearing takes 0 or 1")) != 0,
            .@"--cards" => backend.cards = number orelse wrong("--cards takes a number"),
            .@"--each-layer" => backend.each_layer = (number orelse wrong("--each-layer takes 0 or 1")) != 0,
            .@"--look" => {
                const way = number orelse wrong("--look takes 0, 1 or 2");
                backend.looks = way != 0;
                backend.ordinary = way == 2;
            },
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
    if (options.hearing) backend.ears = init.io;
    backend.forms = options.forms;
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
