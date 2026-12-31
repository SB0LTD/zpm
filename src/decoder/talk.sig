//! Tool calls that are held to the tools, for a model whose answer is a row
//! of messages, each with the one it is for in front (Muse; see
//! messages.sig). form.sig holds calls that are objects of JSON. Here one is
//!
//!   to=NAME<|message|><atem:function_calls>
//!   <atem:invoke name="NAME">
//!   <atem:parameter name="..">..</atem:parameter>
//!   </atem:invoke>
//!   </atem:function_calls>
//!
//! and what is held is whom a message is for, both names, those of the
//! parameters, which of them must be there, none twice, and the value of each:
//! a text as it stands, read as the JSON text that it becomes, and all others
//! as JSON. A value that may be a text or something else is read both ways.
//!
//! It is stricter than the schema in one thing: when a tool names its
//! parameters no others are written, whether its schema allows them or not.
const std = @import("std");
const form = @import("form.sig");
const Form = form.Form;
const State = form.State;

const head_begin = "assistant to=";
const call_begin = "<atem:function_calls>\n<atem:invoke name=\"";
const name_end = "\">\n";
const parameter_begin = "<atem:parameter name=\"";
const parameter_end = "</atem:parameter>";
const call_end = "</atem:invoke>\n</atem:function_calls>";
/// Whom it can write to beside the tools, which come after these.
const people = [_][]const u8{ "self", "user", "commentary" };
/// Parameters of a tool that does not say which it has.
const most_free = 64;
const most_free_name = 100;

/// The tokens that are no text here.
pub const Marks = struct { start: u32 = 0, message: u32 = 0, over: u32 = 0, ends: []const u32 = &.{} };

const Step = enum {
    /// Who writes, and to whom.
    writer,
    to,
    /// A message without rules, and the answer, whose form is not kept here.
    free,
    answer,
    /// It has ended. Another may begin.
    over,
    // In a call, one after the other.
    begin,
    tool,
    tool_end,
    /// At the beginning of a line, and after its "<".
    line,
    tag,
    parameter,
    name,
    name_end,
    value,
    line_end,
    end,
    done,
};
const Now = struct {
    step: Step = .writer,
    /// How much of a fixed text or of a name is read. The first message begins
    /// in the prompt.
    at: u16 = 0,
    /// One of those that begin with what is read of a name.
    like: u16 = 0,
    /// Whom a free message is for, or the number of the tool that is called.
    whom: u16 = 0,
    frame: form.Frame = .{},
    /// Of the value that is read or comes next.
    node: u16 = form.no_node,
    /// How it may still be read: as JSON, as a text.
    json: bool = false,
    text: bool = false,
    /// It may be an object or a list.
    whole: bool = false,
    /// Something but blanks is there.
    begun: bool = false,
    /// How much of `parameter_end` is read, and whether the value could end
    /// where that began.
    end: u8 = 0,
    json_ends: bool = false,
    text_ends: bool = false,
};
const Place = struct {
    now: Now = .{},
    json: State = .{},
    text: State = .{},

    fn copy(to: *Place, from: *const Place) void {
        to.now = from.now;
        if (from.now.json) to.json.copy(&from.json);
        if (from.now.text) to.text.copy(&from.text);
    }
};
const Rooms = struct {
    /// Along one branch of the tree of tokens.
    var path: [form.most_bytes + 1]Place = undefined;
};

/// Why the tools in `f` can not be held to in calls of this kind, or null.
pub fn wrong(f: *const Form) ?[]const u8 {
    for (f.tools[0..f.tool_count]) |t| {
        const called = f.textOf(t.text);
        if (!plain(called)) return "this model's calls can only be held to tools whose names have no quotes, blanks or signs like < and &";
        for (people) |one| if (std.mem.eql(u8, called, one)) return "a tool can not be named self, user or commentary with this model when its calls are held to the tools";
        const o = switch (f.nodes[t.node]) {
            .object => |*o| o,
            else => return "this model's calls can only be held to parameters that are one object, without a choice between several",
        };
        if (o.table != form.no_table) return "this model's calls can not be held to patterns for the names of parameters";
        if (o.names.len > 0 and o.least > o.names.len) return "a tool asks for more parameters than it names";
        for (f.props[o.names.at..][0..o.names.len]) |p| if (!plain(f.textOf(p.text))) return "this model's calls can only be held to parameters whose names have no quotes, blanks or signs like < and &";
    }
    return null;
}
/// It stands in a tag as it is.
fn plain(called: []const u8) bool {
    if (called.len == 0) return false;
    return for (called) |c| {
        if (!named(c)) break false;
    } else true;
}
fn named(c: u8) bool {
    return c > ' ' and c != 0x7f and std.mem.findScalar(u8, "\"\\<>&'", c) == null;
}

pub const Talk = struct {
    on: bool = false,
    table: *form.Table = undefined,
    form: *const Form = undefined,
    marks: Marks = .{},
    /// A tool must be called, and only once.
    must: bool = false,
    once: bool = false,
    /// What it says to the user has a form.
    formed: bool = false,
    /// It may write to itself.
    thinks: bool = true,
    called: bool = false,
    place: Place = .{},

    /// Its prompt ends with the name of who writes. The other fields are set.
    pub fn begin(t: *Talk) void {
        t.on = true;
        t.called = false;
        t.place.now = .{ .at = "assistant".len };
    }
    /// It writes the answer that has a form.
    pub fn answering(t: *const Talk) bool {
        return t.place.now.step == .answer;
    }
    /// The one call that was asked for is whole.
    pub fn finished(t: *const Talk) bool {
        return t.once and t.place.now.step == .done;
    }
    /// How much is ruled out: next to nothing; now and then a token; most.
    pub fn grip(t: *const Talk) enum { free, loose, tight } {
        const n = &t.place.now;
        return switch (n.step) {
            .free, .answer => .free,
            .value => if ((n.json and inText(&t.place.json)) or (n.text and inText(&t.place.text))) .loose else .tight,
            else => .tight,
        };
    }
    fn inText(s: *const State) bool {
        return for (s.threads[0..s.n]) |*one| {
            if (one.now.mode == .text) break true;
        } else false;
    }

    pub fn fits(t: *const Talk, token: u32) bool {
        var trial = t.*;
        return trial.take(token);
    }
    /// How many of these tokens fit one after another. It does not look into
    /// an answer that has a form.
    pub fn fitting(t: *const Talk, tokens: []const u32) usize {
        var trial = t.*;
        return for (tokens, 0..) |token, i| {
            if (trial.answering() or !trial.take(token)) break i;
        } else tokens.len;
    }
    /// The token is written. False: it does not fit, and `t` is of no use.
    pub fn take(t: *Talk, token: u32) bool {
        const n = &t.place.now;
        if (std.mem.findScalar(u32, t.marks.ends, token) != null) return t.mayEnd();
        if (token == t.marks.start) {
            if (n.step != .over) return false;
            n.* = .{};
            return true;
        }
        if (token == t.marks.message) {
            const whom = t.reached() orelse return false;
            n.* = if (whom >= people.len) .{ .step = .begin, .whom = @intCast(whom - people.len) } else .{ .step = if (whom == 1 and t.formed) .answer else .free, .whom = @intCast(whom) };
            return true;
        }
        if (token == t.marks.over) {
            switch (n.step) {
                .free => {},
                .done => {
                    if (t.once) return false;
                    t.called = true;
                },
                else => return false,
            }
            n.* = .{ .step = .over };
            return true;
        }
        if (n.step == .free or n.step == .answer) return true;
        const s = if (token < t.table.count) t.table.of(token) else "";
        for (s) |c| {
            var next: Place = undefined;
            if (!t.step(&t.place, c, &next)) return false;
            t.place.copy(&next);
        }
        return s.len > 0;
    }
    fn mayEnd(t: *const Talk) bool {
        const n = &t.place.now;
        return switch (n.step) {
            .done => true,
            .over => t.called,
            // Never in the middle of a thought.
            .free => n.whom == 1 or (n.whom == 2 and !t.formed and !t.must),
            // (the form says when)
            .answer => true,
            else => false,
        };
    }

    // ── Whom a message is for ───────────────────────────────────────────

    fn count(t: *const Talk) usize {
        return people.len + t.form.tool_count;
    }
    fn nameOf(t: *const Talk, i: usize) []const u8 {
        return if (i < people.len) people[i] else t.form.textOf(t.form.tools[i - people.len].text);
    }
    fn mayAddress(t: *const Talk, i: usize) bool {
        return switch (i) {
            0 => t.thinks,
            1, 2 => !t.must,
            else => true,
        };
    }
    fn reached(t: *const Talk) ?usize {
        const n = &t.place.now;
        if (n.step != .to) return null;
        const read = t.nameOf(n.like)[0..n.at];
        return for (0..t.count()) |i| {
            if (t.mayAddress(i) and std.mem.eql(u8, t.nameOf(i), read)) break i;
        } else null;
    }

    // ── Sign by sign ────────────────────────────────────────────────────

    /// False when nothing goes on so; `to` is another place.
    fn step(t: *const Talk, from: *const Place, c: u8, to: *Place) bool {
        to.now = from.now;
        const n = &to.now;
        const f = t.form;
        switch (from.now.step) {
            .writer => return spell(n, head_begin, c, .to),
            .to => {
                const read = t.nameOf(n.like)[0..n.at];
                return for (0..t.count()) |i| {
                    if (t.mayAddress(i) and goesOn(t.nameOf(i), read, c)) {
                        n.like = @intCast(i);
                        n.at += 1;
                        break true;
                    }
                } else false;
            },
            .free, .answer => return true,
            .over, .done => return false,
            .begin => return spell(n, call_begin, c, .tool),
            .tool => return spell(n, t.nameOf(people.len + n.whom), c, .tool_end),
            .tool_end => return spell(n, name_end, c, .line),
            .line => {
                n.step = .tag;
                return c == '<';
            },
            .tag => {
                // The first two signs of either are read.
                n.at = 2;
                if (c == call_end[1]) {
                    n.step = .end;
                    return f.complete(t.tool(n), &n.frame);
                }
                n.step = .parameter;
                return c == parameter_begin[1] and t.more(n);
            },
            .parameter => {
                n.like = 0;
                return spell(n, parameter_begin, c, .name);
            },
            .name => return t.naming(n, c),
            .name_end => return c == '>' and t.open(to),
            .value => return t.valued(from, c, to),
            .line_end => {
                n.step = .line;
                return c == '\n';
            },
            .end => return spell(n, call_end, c, .done),
        }
    }
    /// One sign more of a text that is fixed, and `next` after it.
    fn spell(n: *Now, text: []const u8, c: u8, next: Step) bool {
        if (text[n.at] != c) return false;
        n.at += 1;
        if (n.at == text.len) {
            n.at = 0;
            n.step = next;
        }
        return true;
    }
    fn goesOn(whole: []const u8, read: []const u8, c: u8) bool {
        return whole.len > read.len and whole[read.len] == c and std.mem.startsWith(u8, whole, read);
    }

    fn tool(t: *const Talk, n: *const Now) *const form.ObjectNode {
        return &t.form.nodes[t.form.tools[n.whom].node].object;
    }
    /// A parameter may come.
    fn more(t: *const Talk, n: *const Now) bool {
        const o = t.tool(n);
        if (o.names.len == 0) return n.frame.count < most_free and t.form.mayAdd(o, &n.frame, 0);
        return for (0..o.names.len) |i| {
            if (t.form.mayName(o, &n.frame, i, 0)) break true;
        } else false;
    }
    fn naming(t: *const Talk, n: *Now, c: u8) bool {
        const f = t.form;
        const o = t.tool(n);
        if (o.names.len == 0) {
            if (c != '"') {
                n.at += 1;
                return named(c) and n.at <= most_free_name;
            }
            if (n.at == 0) return false;
            n.frame.count += 1;
            n.node = o.extra;
        } else {
            const all = f.props[o.names.at..][0..o.names.len];
            const read = f.textOf(all[n.like].text)[0..n.at];
            if (c != '"') {
                return for (all, 0..) |p, i| {
                    if (f.mayName(o, &n.frame, i, 0) and goesOn(f.textOf(p.text), read, c)) {
                        n.like = @intCast(i);
                        n.at += 1;
                        break true;
                    }
                } else false;
            }
            const which = for (all, 0..) |p, i| {
                if (f.mayName(o, &n.frame, i, 0) and std.mem.eql(u8, f.textOf(p.text), read)) break i;
            } else return false;
            n.frame.seen |= @as(u64, 1) << @intCast(which);
            n.node = all[which].node;
        }
        n.at = 0;
        n.step = .name_end;
        return true;
    }

    // ── A value ─────────────────────────────────────────────────────────

    const Kinds = struct { json: bool = false, text: bool = false, whole: bool = false };
    fn kindsOf(f: *const Form, node: u16, to: *Kinds, deep: usize) void {
        switch (f.nodes[node]) {
            .text => to.text = true,
            .number => to.json = true,
            .list, .object => {
                to.json = true;
                to.whole = true;
            },
            .words => |s| for (f.spans[s.at..][0..s.len]) |one| {
                const word = f.textOf(one);
                if (word.len > 0 and word[0] == '"') to.text = true else to.json = true;
                if (word.len > 0 and (word[0] == '{' or word[0] == '[')) to.whole = true;
            },
            .choice => |s| if (deep < 32) for (f.links[s.at..][0..s.len]) |one| kindsOf(f, one, to, deep + 1),
            .row => {},
        }
    }
    fn open(t: *const Talk, to: *Place) bool {
        const n = &to.now;
        var kinds: Kinds = .{};
        kindsOf(t.form, n.node, &kinds, 0);
        n.step = .value;
        n.end = 0;
        n.begun = false;
        n.whole = kinds.whole;
        n.json = kinds.json;
        n.text = false;
        if (kinds.json) to.json.begin(n.node, false);
        if (kinds.text) {
            var start: State = undefined;
            start.begin(n.node, false);
            n.text = start.step(t.form, '"', &to.text);
        }
        return n.json or n.text;
    }
    /// Its end is the first `parameter_end`, wherever that stands: so it is
    /// read by all others too.
    fn valued(t: *const Talk, from: *const Place, c: u8, to: *Place) bool {
        const f = t.form;
        const was = &from.now;
        const n = &to.now;
        if (c == parameter_end[was.end] or c == parameter_end[0]) {
            const at = if (c == parameter_end[was.end]) was.end else 0;
            if (at == 0) {
                n.json_ends = was.json and from.json.whole(f);
                n.text_ends = was.text and closes(f, &from.text);
            }
            n.end = at + 1;
            if (n.end == parameter_end.len) {
                n.step = .line_end;
                n.json = false;
                n.text = false;
                return n.json_ends or n.text_ends;
            }
        } else n.end = 0;
        if (!was.begun and !std.ascii.isWhitespace(c)) {
            n.begun = true;
            // A text stands there without quotes, and what begins like an
            // object or a list is taken for one where that may come.
            if (c == '"') n.json = false;
            if ((c == '{' or c == '[') and n.whole) n.text = false;
        }
        n.json = n.json and from.json.step(f, c, &to.json);
        n.text = n.text and push(f, &from.text, c, &to.text);
        return n.json or n.text or (n.end > 0 and (n.json_ends or n.text_ends));
    }
    fn closes(f: *const Form, s: *const State) bool {
        var after: State = undefined;
        return s.step(f, '"', &after) and after.whole(f);
    }
    /// A sign of a text as JSON has it; form.sig writes texts down alike.
    fn push(f: *const Form, from: *const State, c: u8, to: *State) bool {
        var b: [6]u8 = undefined;
        const signs: []const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            8 => "\\b",
            12 => "\\f",
            0...7, 11, 14...31 => std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch unreachable,
            else => signs: {
                b[0] = c;
                break :signs b[0..1];
            },
        };
        if (!from.step(f, signs[0], to)) return false;
        for (signs[1..]) |one| {
            var next: State = undefined;
            if (!to.step(f, one, &next)) return false;
            to.copy(&next);
        }
        return true;
    }

    // ── All tokens at once ──────────────────────────────────────────────

    /// Takes the tokens out of `scores` that do not fit. Not for a message
    /// without rules.
    pub fn apply(t: *const Talk, scores: []f32) void {
        const tree = t.table;
        const bits = tree.empty();
        const path = &Rooms.path;
        path[0].copy(&t.place);
        var i: usize = 0;
        while (i < tree.size) {
            const d = tree.depth[i] & 0x7f;
            if (!t.step(&path[d], tree.letter[i], &path[d + 1])) {
                i = tree.after[i];
                continue;
            }
            tree.setAll(bits, tree.token[i]);
            i += 1;
        }
        for ([_]u32{ t.marks.start, t.marks.message, t.marks.over }) |id| t.allow(bits, id);
        for (t.marks.ends) |id| t.allow(bits, id);
        for (scores, 0..) |*x, id| {
            if (id >= tree.count or (bits[id / 64] >> @intCast(id % 64)) & 1 == 0) x.* = form.never;
        }
    }
    fn allow(t: *const Talk, bits: []u64, id: u32) void {
        if (id < t.table.count and t.fits(id)) form.Table.set(bits, id);
    }
};

test {
    _ = @import("talk_tests.sig");
}
