//! Putting rows into the form training wants: a conversation, an
//! instruction with its answer, a better and a worse answer, an answer that
//! is marked good or bad, two texts that belong together, a question with
//! options and the right one, or plain text.
//! Which column plays which part is found from names and first rows; the
//! user's own choice always wins.
const std = @import("std");
const json = @import("json_pull");
const rows = @import("rows.sig");
const Value = rows.Value;

pub const Form = enum {
    chat,
    instruction,
    preference,
    text,
    /// One answer, and whether it is a good one.
    labelled,
    /// A question or text, and the text that belongs to it: for a model that
    /// finds texts.
    pairs,
    /// A text, and which of the options is right: for a model that decides.
    decision,

    pub fn label(f: Form) []const u8 {
        return switch (f) {
            .chat => "Conversation",
            .instruction => "Instruction and answer",
            .preference => "Better and worse answer",
            .text => "Plain text",
            .labelled => "Answer marked good or bad",
            .pairs => "Two texts that belong together",
            .decision => "Text and the right option",
        };
    }
    /// The parts a column can play in this form.
    pub fn parts(f: Form) []const Part {
        return switch (f) {
            .chat => &.{ .messages, .system, .user, .assistant, .pictures },
            .instruction => &.{ .instruction, .input, .output },
            .preference => &.{ .prompt, .chosen, .rejected },
            .text => &.{.text},
            .labelled => &.{ .prompt, .answer, .good },
            .pairs => &.{ .anchor, .positive, .negative },
            .decision => &.{ .state, .right, .asked, .options, .kind },
        };
    }
};

pub const Part = enum { messages, system, user, assistant, instruction, input, output, prompt, chosen, rejected, text, answer, good, anchor, positive, negative, pictures, state, right, asked, options, kind };
const n_parts = std.enums.values(Part).len;

/// Names seen for each part, best first.
const usual = std.enums.directEnumArray(Part, []const []const u8, 0, .{
    .messages = &.{ "messages", "conversations", "conversation", "dialog", "dialogue", "chat", "turns" },
    .system = &.{ "system", "system_prompt", "system_message", "persona" },
    .user = &.{ "user", "human", "question", "query", "prompt", "instruction", "problem", "input" },
    .assistant = &.{ "assistant", "gpt", "answer", "response", "completion", "output", "reply", "solution", "model" },
    .instruction = &.{ "instruction", "instructions", "question", "query", "prompt", "problem", "task" },
    .input = &.{ "input", "context", "passage", "tables", "schema" },
    .output = &.{ "output", "response", "answer", "completion", "solution", "target", "reply", "sql", "query" },
    .prompt = &.{ "prompt", "question", "instruction", "query", "input" },
    .chosen = &.{ "chosen", "preferred", "better", "accepted", "chosen_response", "preferred_output" },
    .rejected = &.{ "rejected", "dispreferred", "worse", "rejected_response", "non_preferred_output" },
    .text = &.{ "text", "content", "document", "body", "article", "passage" },
    .answer = &.{ "answer", "completion", "response", "output", "reply", "generation" },
    .good = &.{ "good", "label", "is_good", "desirable", "liked", "accepted", "thumbs_up", "thumbs", "rating", "feedback" },
    .anchor = &.{ "anchor", "sentence1", "sentence_a", "text1", "query", "question", "title" },
    .positive = &.{ "positive", "pos", "sentence2", "sentence_b", "text2", "passage", "document", "answer", "text", "content" },
    .negative = &.{ "negative", "neg", "hard_negative", "sentence3", "sentence_c" },
    .pictures = &.{ "images", "image", "pictures", "picture", "photos", "photo", "img", "image_path", "image_file", "file_name" },
    .state = &.{ "state", "text", "sentence", "content", "message", "input", "document", "passage", "review", "body", "title" },
    .right = &.{ "answer", "label_text", "label_name", "label", "labels", "class", "category", "intent", "topic", "sentiment", "target", "score", "rating", "stars", "output" },
    .asked = &.{ "instructions", "question", "query" },
    .options = &.{ "criteria", "options", "choices" },
    .kind = &.{ "type", "question_type" },
});
/// Only these say by themselves that two texts belong together.
const sure_pairs = [_][]const u8{ "anchor", "sentence1", "sentence_a", "text1", "positive", "pos" };

/// Which column plays each part. Names point into the caller's columns.
pub const Mapping = struct {
    form: Form,
    columns: [n_parts]?[]const u8 = @splat(null),

    pub fn get(m: *const Mapping, p: Part) ?[]const u8 {
        return m.columns[@backingInt(p)];
    }
    /// Give a part to a column. The column loses any other part.
    pub fn set(m: *Mapping, p: Part, column: ?[]const u8) void {
        if (column) |c| for (&m.columns) |*x| {
            if (x.* != null and std.mem.eql(u8, x.*.?, c)) x.* = null;
        };
        m.columns[@backingInt(p)] = column;
    }
    pub fn partOf(m: *const Mapping, column: []const u8) ?Part {
        for (m.form.parts()) |p| if (m.get(p)) |c| if (std.mem.eql(u8, c, column)) return p;
        return null;
    }
    /// Null when rows can be made; else what is missing.
    pub fn missing(m: *const Mapping) ?[]const u8 {
        return switch (m.form) {
            .chat => if (m.get(.messages) != null or (m.get(.user) != null and m.get(.assistant) != null)) null else "Choose the column with the messages, or one for the user and one for the assistant.",
            .instruction => if (m.get(.instruction) == null) "Choose the column with the instruction." else if (m.get(.output) == null) "Choose the column with the answer." else null,
            .preference => if (m.get(.chosen) == null) "Choose the column with the better answer." else if (m.get(.rejected) == null) "Choose the column with the worse answer." else null,
            .text => if (m.get(.text) == null) "Choose the column with the text." else null,
            .labelled => if (m.get(.answer) == null) "Choose the column with the answer." else if (m.get(.good) == null) "Choose the column that says whether the answer is good." else null,
            .pairs => if (m.get(.anchor) == null) "Choose the column with the question or the first text." else if (m.get(.positive) == null) "Choose the column with the text that belongs to it." else null,
            .decision => if (m.get(.state) == null) "Choose the column with the text to decide on." else if (m.get(.right) == null) "Choose the column with the right option." else null,
        };
    }
    /// The same columns in the matching parts of another form.
    pub fn as(m: *const Mapping, form: Form) Mapping {
        var out: Mapping = .{ .form = form };
        for ([_][]const Part{ &.{ .user, .instruction, .prompt, .anchor }, &.{ .assistant, .output, .chosen, .text, .answer, .positive }, &.{ .system, .input }, &.{ .rejected, .negative } }) |same| {
            const from = for (same) |p| {
                if (m.get(p)) |c| break c;
            } else continue;
            for (same) |p| for (form.parts()) |q| {
                if (p == q) out.columns[@backingInt(p)] = from;
            };
        }
        // A text and its class are never both parts of another form's row.
        if (form == .decision) {
            const text = m.get(.text) orelse m.get(.instruction) orelse m.get(.user) orelse m.get(.prompt);
            if (text) |c| out.columns[@backingInt(Part.state)] = c;
            if (m.get(.output) orelse m.get(.assistant)) |c| out.columns[@backingInt(Part.right)] = c;
        } else if (m.form == .decision) for (form.parts()) |q| switch (q) {
            .text, .instruction, .user, .prompt, .anchor => out.columns[@backingInt(q)] = m.get(.state),
            .output, .assistant => out.columns[@backingInt(q)] = m.get(.right),
            else => {},
        };
        if (form == .chat) for ([_]Part{ .messages, .pictures }) |p| {
            out.columns[@backingInt(p)] = m.get(p);
        };
        return out;
    }
};

fn columnNamed(columns: []const []const u8, names: []const []const u8, taken: *const Mapping) ?[]const u8 {
    for (names) |n| for (columns) |c| if (std.ascii.eqlIgnoreCase(c, n) and taken.partOf(c) == null) return c;
    return null;
}

/// The likely parts for one form.
pub fn suggest(form: Form, columns: []const []const u8, sample: []const u8) Mapping {
    var m: Mapping = .{ .form = form };
    for (form.parts()) |p| {
        if (form == .chat and p != .messages and p != .pictures and m.get(.messages) != null) continue;
        const c = columnNamed(columns, usual[@backingInt(p)], &m) orelse continue;
        if (p == .messages and !isMessages(rows.get(sample, c))) continue;
        if (p == .good and mark(rows.get(sample, c)) == null) continue;
        if (p == .kind and typeOf(rows.get(sample, c)) == null) continue;
        if (p == .pictures and !isPicture(rows.get(sample, c))) continue;
        m.set(p, c);
    }
    if (form == .chat and m.get(.messages) == null) for (columns) |c| if (isMessages(rows.get(sample, c))) {
        const pictures = m.get(.pictures);
        m = .{ .form = .chat };
        m.set(.pictures, pictures);
        m.set(.messages, c);
        break;
    };
    return m;
}

/// The form a table most likely has. Look at `missing` to know if it is
/// ready or the user has to choose.
pub fn detect(columns: []const []const u8, sample: []const u8) Mapping {
    for ([_]Form{ .decision, .preference, .labelled, .pairs, .chat, .instruction, .text }) |f| {
        const m = suggest(f, columns, sample);
        if (m.missing() != null) continue;
        // Only rows that were made for it: any table has a text and a label.
        if (f == .decision and !(std.ascii.eqlIgnoreCase(m.get(.state).?, "state") and (m.get(.options) != null or m.get(.asked) != null))) continue;
        if (f == .pairs and !sure(m.get(.anchor).?) and !sure(m.get(.positive).?)) continue;
        // {user, assistant} as names mean a conversation; question and
        // answer are an instruction, which has no place for pictures.
        if (f == .chat and m.get(.messages) == null and m.get(.pictures) == null and !std.ascii.eqlIgnoreCase(m.get(.assistant).?, "assistant") and !std.ascii.eqlIgnoreCase(m.get(.assistant).?, "gpt")) continue;
        return m;
    }
    if (columns.len == 1 and rows.get(sample, columns[0]).kind() == .string) {
        var m: Mapping = .{ .form = .text };
        m.set(.text, columns[0]);
        return m;
    }
    return suggest(.instruction, columns, sample);
}

fn sure(column: []const u8) bool {
    for (sure_pairs) |x| if (std.ascii.eqlIgnoreCase(x, column)) return true;
    return false;
}

fn isMessages(v: Value) bool {
    if (v.kind() != .list) return false;
    var it = v.items();
    const first = it.next() orelse return false;
    return first.kind() == .object and roleValue(first).kind() == .string and contentValue(first).kind() != .missing;
}
fn roleValue(v: Value) Value {
    const r = v.get("role");
    return if (r.kind() != .missing) r else v.get("from");
}
fn contentValue(v: Value) Value {
    const c = v.get("content");
    return if (c.kind() != .missing) c else v.get("value");
}

/// A picture, the name of its file, or a list of them.
fn isPicture(v: Value) bool {
    switch (v.kind()) {
        .string => {
            const s = v.escaped().?;
            if (std.mem.startsWith(u8, s, "data:image")) return true;
            for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".bmp" }) |x| if (std.ascii.endsWithIgnoreCase(s, x)) return true;
            return false;
        },
        .object => {
            for ([_][]const u8{ "bytes", "path", "url" }) |k| if (v.get(k).kind() == .string and isPicture(v.get(k))) return true;
            return false;
        },
        .list => {
            var it = v.items();
            return isPicture(it.next() orelse return false);
        },
        else => return false,
    }
}
/// The row shows pictures: from a column of their own, or between the words
/// of its messages.
pub fn hasPictures(m: *const Mapping, row: []const u8) bool {
    if (m.form != .chat) return false;
    const own = cellOf(m, .pictures, row);
    if (own.kind() == .list) {
        var it = own.items();
        if (it.next() != null) return true;
    } else if (!blank(own)) return true;
    var all = cellOf(m, .messages, row).items();
    while (all.next()) |x| {
        var pieces = contentValue(x).items();
        while (pieces.next()) |y| if (y.get("type").is("image") or y.get("type").is("image_url")) return true;
    }
    return false;
}
/// The row to look at, with the pictures inside it cut short. Null: it is
/// too long all the same.
pub fn short(row: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < row.len) {
        var piece: []const u8 = row[i .. i + 1];
        var more: []const u8 = "";
        if (row[i] == '"') {
            var end = i + 1;
            while (end < row.len and row[end] != '"') end += if (row[end] == '\\') 2 else 1;
            if (end >= row.len) return null;
            piece = row[i .. end + 1];
            if (piece.len > 200 and std.mem.startsWith(u8, piece[1..], "data:")) {
                const most: usize = 60;
                piece = piece[0 .. std.mem.indexOfScalar(u8, piece[0..most], '\\') orelse most];
                more = "...\"";
            }
            i = end + 1;
        } else i += 1;
        if (piece.len + more.len > out.len - n) return null;
        @memcpy(out[n..][0..piece.len], piece);
        n += piece.len;
        @memcpy(out[n..][0..more.len], more);
        n += more.len;
    }
    return out[0..n];
}

/// The type of a question, as a decision model knows them.
fn typeOf(v: Value) ?[]const u8 {
    for ([_][]const u8{ "choice", "score", "noul" }) |x| if (v.is(x)) return x;
    return null;
}
/// What a cell says of an answer: true for a good one. Null: it says nothing
/// that is understood.
fn mark(v: Value) ?bool {
    if (v.boolean()) |b| return b;
    if (v.kind() == .number) return if (v.float()) |x| (if (x == 1) true else if (x == 0 or x == -1) false else null) else null;
    const s = std.mem.trim(u8, v.escaped() orelse return null, " ");
    for ([_][]const u8{ "true", "yes", "good", "1", "up", "positive", "desirable", "liked" }) |x| if (std.ascii.eqlIgnoreCase(s, x)) return true;
    for ([_][]const u8{ "false", "no", "bad", "0", "-1", "down", "negative", "undesirable", "disliked" }) |x| if (std.ascii.eqlIgnoreCase(s, x)) return false;
    return null;
}

const Role = enum { system, user, assistant, tool };
fn roleOf(v: Value) ?Role {
    const s = v.escaped() orelse return null;
    const map = .{ .{ "system", Role.system }, .{ "developer", Role.system }, .{ "user", Role.user }, .{ "human", Role.user }, .{ "assistant", Role.assistant }, .{ "gpt", Role.assistant }, .{ "model", Role.assistant }, .{ "bot", Role.assistant }, .{ "chatgpt", Role.assistant }, .{ "tool", Role.tool }, .{ "function", Role.tool }, .{ "observation", Role.tool }, .{ "ipython", Role.tool } };
    inline for (map) |m| if (std.ascii.eqlIgnoreCase(s, m[0])) return m[1];
    return null;
}

/// What can be wrong with a row. Rows with a fatal one teach nothing or the
/// wrong thing and are left out; the others are worth a look.
pub const Fault = enum {
    no_messages,
    unknown_role,
    empty_question,
    empty_answer,
    no_answer,
    ends_with_user,
    system_not_first,
    repeated_role,
    same_answers,
    empty_text,
    too_long,
    no_mark,

    pub fn fatal(f: Fault) bool {
        return switch (f) {
            .no_messages, .unknown_role, .empty_answer, .no_answer, .same_answers, .empty_text, .too_long, .no_mark => true,
            else => false,
        };
    }
    pub fn text(f: Fault) []const u8 {
        return switch (f) {
            .no_messages => "There are no messages.",
            .unknown_role => "A message has a role that is not known.",
            .empty_question => "The question is empty.",
            .empty_answer => "The answer is empty.",
            .no_answer => "The assistant never answers.",
            .ends_with_user => "The conversation ends with the user. The last message is not learned from.",
            .system_not_first => "A system message is not at the start.",
            .repeated_role => "The same side speaks twice in a row.",
            .same_answers => "The better and the worse answer are the same.",
            .empty_text => "The text is empty.",
            .too_long => "The row is too long.",
            .no_mark => "Nothing says whether the answer is good: true or false, yes or no, 1 or 0.",
        };
    }
};
pub const Faults = std.enums.EnumSet(Fault);

pub fn anyFatal(f: Faults) bool {
    var it = f.iterator();
    while (it.next()) |x| if (x.fatal()) return true;
    return false;
}

pub const Made = struct { row: []const u8, faults: Faults };

/// One row in the form's own shape:
/// {"messages":[{"role","content"}]} with "images":[...] where a column has
/// them, {"instruction","input","output"},
/// {"prompt","chosen","rejected"}, {"prompt","answer","good"},
/// {"anchor","positive","negative"}, {"state","answer"} with "instructions",
/// "criteria" and "type" where a column has them, or {"text"}.
pub fn make(m: *const Mapping, row: []const u8, out: []u8) Made {
    var w = json.Writer.init(out);
    var f: Faults = .empty;
    w.beginObject();
    switch (m.form) {
        .chat => {
            w.key("messages");
            if (m.get(.messages)) |c| messages(&w, rows.get(row, c), &f, true) else {
                w.beginArray();
                for ([_]Part{ .system, .user, .assistant }, [_][]const u8{ "system", "user", "assistant" }) |p, role| {
                    const v = if (m.get(p)) |c| rows.get(row, c) else Value{};
                    if (blank(v)) {
                        if (p == .user) f.insert(.empty_question);
                        if (p == .assistant) f.insert(.empty_answer);
                        if (p == .system) continue;
                    }
                    w.beginObject();
                    w.field("role", role);
                    w.key("content");
                    string(&w, v);
                    w.endObject();
                }
                w.endArray();
            }
            if (m.get(.pictures) != null) {
                const v = cellOf(m, .pictures, row);
                w.key("images");
                if (v.kind() == .list) w.raw(v.raw) else {
                    w.beginArray();
                    if (!blank(v)) w.raw(v.raw);
                    w.endArray();
                }
            }
        },
        .instruction => {
            const q = cellOf(m, .instruction, row);
            const a = cellOf(m, .output, row);
            if (blank(q)) f.insert(.empty_question);
            if (blank(a)) f.insert(.empty_answer);
            for ([_][]const u8{ "instruction", "input", "output" }, [_]Value{ q, cellOf(m, .input, row), a }) |k, v| {
                w.key(k);
                string(&w, v);
            }
        },
        .preference => {
            var p = cellOf(m, .prompt, row);
            // {"input":{"messages":[...]},"preferred_output":[...],...}
            if (p.kind() == .object and isMessages(p.get("messages"))) p = p.get("messages");
            const a = cellOf(m, .chosen, row);
            const b = cellOf(m, .rejected, row);
            if (blank(a) or blank(b)) f.insert(.empty_answer);
            if (std.mem.eql(u8, a.raw, b.raw)) f.insert(.same_answers);
            // Whole conversations hold the question themselves.
            const whole = isMessages(a) and isMessages(b);
            if (blank(p) and !whole) f.insert(.empty_question);
            if (!blank(p)) {
                w.key("prompt");
                if (isMessages(p)) {
                    var none: Faults = .empty;
                    messages(&w, p, &none, false);
                } else string(&w, p);
            }
            for ([_][]const u8{ "chosen", "rejected" }, [_]Value{ a, b }) |k, v| {
                w.key(k);
                if (whole) messages(&w, v, &f, true) else string(&w, v);
            }
        },
        .text => {
            const v = cellOf(m, .text, row);
            if (blank(v)) f.insert(.empty_text);
            w.key("text");
            string(&w, v);
        },
        .labelled => {
            var p = cellOf(m, .prompt, row);
            if (p.kind() == .object and isMessages(p.get("messages"))) p = p.get("messages");
            const a = cellOf(m, .answer, row);
            const whole = isMessages(a);
            if (blank(a)) f.insert(.empty_answer);
            if (blank(p) and !whole) f.insert(.empty_question);
            if (!blank(p)) {
                w.key("prompt");
                if (isMessages(p)) {
                    var none: Faults = .empty;
                    messages(&w, p, &none, false);
                } else string(&w, p);
            }
            w.key("answer");
            if (whole) messages(&w, a, &f, true) else string(&w, a);
            const good = mark(cellOf(m, .good, row));
            if (good == null) f.insert(.no_mark);
            w.key("good");
            w.boolean(good orelse false);
        },
        .pairs => for ([_]Part{ .anchor, .positive, .negative }) |p| {
            var v = cellOf(m, p, row);
            // Of several texts the first.
            if (v.kind() == .list) {
                var it = v.items();
                v = it.next() orelse Value{};
            }
            if (blank(v)) {
                if (p == .negative) continue;
                f.insert(.empty_text);
            }
            w.key(@tagName(p));
            string(&w, v);
        },
        .decision => {
            const state = cellOf(m, .state, row);
            const right = cellOf(m, .right, row);
            if (blank(state)) f.insert(.empty_text);
            if (blank(right) or right.kind() == .list or right.kind() == .object) f.insert(.empty_answer);
            // Values stay what they are: an object is read as JSON, and a
            // number may count the options.
            for ([_][]const u8{ "state", "answer" }, [_]Value{ state, right }) |k, v| {
                w.key(k);
                if (v.kind() == .missing or v.kind() == .null_) w.string("") else w.raw(v.raw);
            }
            if (m.get(.asked) != null) {
                const v = cellOf(m, .asked, row);
                if (blank(v)) f.insert(.empty_question) else {
                    w.key("instructions");
                    w.raw(v.raw);
                }
            }
            const options = cellOf(m, .options, row);
            if (!blank(options)) {
                w.key("criteria");
                if (options.kind() == .string) split(&w, options.raw[1 .. options.raw.len - 1]) else w.raw(options.raw);
            }
            if (typeOf(cellOf(m, .kind, row))) |x| w.field("type", x);
        },
    }
    w.endObject();
    if (w.overflow) {
        f.insert(.too_long);
        return .{ .row = "", .faults = f };
    }
    return .{ .row = w.bytes(), .faults = f };
}

fn cellOf(m: *const Mapping, p: Part, row: []const u8) Value {
    return rows.get(row, m.get(p) orelse return .{});
}
fn blank(v: Value) bool {
    return switch (v.kind()) {
        .missing, .null_ => true,
        .string => std.mem.trim(u8, v.escaped().?, " ").len == 0,
        else => false,
    };
}
/// The names in one text, with `;` between them, as a list. `inside` is what
/// stands between the quotes, with its signs escaped.
fn split(w: *json.Writer, inside: []const u8) void {
    w.beginArray();
    var it = std.mem.tokenizeScalar(u8, inside, ';');
    while (it.next()) |x| {
        const name = std.mem.trim(u8, x, " ");
        if (name.len == 0) continue;
        // One value, in three pieces: its signs are escaped already.
        for ([_][]const u8{ "\"", name, "\"" }, 0..) |piece, i| {
            if (i > 0) w.after_key = true;
            w.raw(piece);
        }
    }
    w.endArray();
}
/// The value as a JSON string.
fn string(w: *json.Writer, v: Value) void {
    switch (v.kind()) {
        .string => w.raw(v.raw),
        .missing, .null_ => w.string(""),
        else => w.string(v.raw),
    }
}

fn messages(w: *json.Writer, list: Value, f: *Faults, whole: bool) void {
    w.beginArray();
    defer w.endArray();
    var it = list.items();
    var n: usize = 0;
    var last: ?Role = null;
    var answered = false;
    while (it.next()) |x| : (n += 1) {
        const role = roleOf(roleValue(x)) orelse {
            f.insert(.unknown_role);
            continue;
        };
        const c = contentValue(x);
        if (role == .system and n > 0) f.insert(.system_not_first);
        if (last == role and role != .tool) f.insert(.repeated_role);
        if (blank(c)) {
            // (a call of a tool has no text of its own)
            if (role == .assistant and x.get("tool_calls").kind() != .list) f.insert(.empty_answer);
            if (role == .user) f.insert(.empty_question);
        }
        if (role == .assistant) answered = true;
        last = role;
        w.beginObject();
        w.field("role", @tagName(role));
        w.key("content");
        // Text with pictures stays a list of parts.
        if (c.kind() == .list) w.raw(c.raw) else string(w, c);
        for ([_][]const u8{ "tool_calls", "tool_call_id", "name" }) |k| if (x.get(k).kind() != .missing and x.get(k).kind() != .null_) {
            w.key(k);
            w.raw(x.get(k).raw);
        };
        // 0: the answer is read, but not learned.
        if (role == .assistant and x.get("weight").kind() == .number) {
            w.key("weight");
            w.raw(x.get("weight").raw);
        }
        w.endObject();
    }
    if (!whole) return;
    if (n == 0) return f.insert(.no_messages);
    if (!answered) f.insert(.no_answer);
    if (last == .user) f.insert(.ends_with_user);
}

/// Counts of what was found over many rows.
pub const Report = struct {
    rows: u64 = 0,
    left_out: u64 = 0,
    counts: [std.enums.values(Fault).len]u64 = @splat(0),
    /// The first row with each.
    first: [std.enums.values(Fault).len]u64 = @splat(0),

    pub fn add(r: *Report, row: u64, f: Faults) void {
        r.rows += 1;
        r.left_out += @intFromBool(anyFatal(f));
        var it = f.iterator();
        while (it.next()) |x| {
            const i = @backingInt(x);
            if (r.counts[i] == 0) r.first[i] = row;
            r.counts[i] += 1;
        }
    }
};

const testing = std.testing;
fn expectMade(m: *const Mapping, row: []const u8, want: []const u8, faults: []const Fault) !void {
    var b: [1024]u8 = undefined;
    const got = make(m, row, &b);
    try testing.expectEqualStrings(want, got.row);
    try testing.expectEqual(faults.len, got.faults.count());
    for (faults) |f| try testing.expect(got.faults.contains(f));
    try testing.expect(rows.valid(got.row));
}

test "training: forms are found and rows made" {
    var room: [256]u8 = undefined;
    const gpt = "{\"id\":4,\"conversations\":[{\"from\":\"system\",\"value\":\"S\"},{\"from\":\"human\",\"value\":\"Q\\n\"},{\"from\":\"gpt\",\"value\":\"A\"}]}";
    var m = detect(&.{ "id", "conversations" }, gpt);
    try testing.expect(m.form == .chat and m.missing() == null);
    try expectMade(&m, gpt, "{\"messages\":[{\"role\":\"system\",\"content\":\"S\"},{\"role\":\"user\",\"content\":\"Q\\n\"},{\"role\":\"assistant\",\"content\":\"A\"}]}", &.{});
    try expectMade(&m, "{\"conversations\":[{\"from\":\"human\",\"value\":\"\"},{\"from\":\"alien\",\"value\":\"x\"}]}", "{\"messages\":[{\"role\":\"user\",\"content\":\"\"}]}", &.{ .empty_question, .unknown_role, .no_answer, .ends_with_user });

    m = detect(&.{ "Question", "Answer", "source" }, "{\"Question\":\"q\",\"Answer\":\"a\",\"source\":\"s\"}");
    try testing.expect(m.form == .instruction);
    try expectMade(&m, "{\"Question\":\"q\",\"Answer\":42}", "{\"instruction\":\"q\",\"input\":\"\",\"output\":\"42\"}", &.{});
    // An answer that is read and not learned; the weight of others says nothing.
    const some = "{\"messages\":[{\"role\":\"user\",\"content\":\"q\",\"weight\":1},{\"role\":\"assistant\",\"content\":\"a\",\"weight\":0},{\"role\":\"assistant\",\"content\":\"b\",\"weight\":null}]}";
    const chats = detect(&.{"messages"}, some);
    try expectMade(&chats, some, "{\"messages\":[{\"role\":\"user\",\"content\":\"q\"},{\"role\":\"assistant\",\"content\":\"a\",\"weight\":0},{\"role\":\"assistant\",\"content\":\"b\"}]}", &.{.repeated_role});
    const c = m.as(.chat);
    try expectMade(&c, "{\"Question\":\"q\",\"Answer\":\"a\"}", "{\"messages\":[{\"role\":\"user\",\"content\":\"q\"},{\"role\":\"assistant\",\"content\":\"a\"}]}", &.{});

    m = detect(&.{ "prompt", "chosen", "rejected" }, "{}");
    try testing.expect(m.form == .preference);
    try expectMade(&m, "{\"prompt\":\"p\",\"chosen\":\"x\",\"rejected\":\"x\"}", "{\"prompt\":\"p\",\"chosen\":\"x\",\"rejected\":\"x\"}", &.{.same_answers});
    const talk = "[{\"role\":\"user\",\"content\":\"p\"},{\"role\":\"assistant\",\"content\":\"x\"}]";
    try expectMade(&m, "{\"chosen\":" ++ talk ++ ",\"rejected\":[{\"role\":\"user\",\"content\":\"p\"},{\"role\":\"assistant\",\"content\":\"y\"}]}", "{\"chosen\":" ++ talk ++ ",\"rejected\":[{\"role\":\"user\",\"content\":\"p\"},{\"role\":\"assistant\",\"content\":\"y\"}]}", &.{});

    const api = "{\"input\":{\"messages\":[{\"role\":\"user\",\"content\":\"p\"}]},\"preferred_output\":[{\"role\":\"assistant\",\"content\":\"x\"}],\"non_preferred_output\":[{\"role\":\"assistant\",\"content\":\"y\"}]}";
    m = detect(&.{ "input", "preferred_output", "non_preferred_output" }, api);
    try testing.expect(m.form == .preference and m.missing() == null);
    try expectMade(&m, api, "{\"prompt\":[{\"role\":\"user\",\"content\":\"p\"}],\"chosen\":[{\"role\":\"assistant\",\"content\":\"x\"}],\"rejected\":[{\"role\":\"assistant\",\"content\":\"y\"}]}", &.{});

    // An answer and what somebody thought of it.
    m = detect(&.{ "prompt", "completion", "label" }, "{\"prompt\":\"p\",\"completion\":\"c\",\"label\":true}");
    try testing.expect(m.form == .labelled and m.missing() == null);
    try expectMade(&m, "{\"prompt\":\"p\",\"completion\":\"c\",\"label\":\"No\"}", "{\"prompt\":\"p\",\"answer\":\"c\",\"good\":false}", &.{});
    try expectMade(&m, "{\"prompt\":\"p\",\"completion\":\"c\",\"label\":1}", "{\"prompt\":\"p\",\"answer\":\"c\",\"good\":true}", &.{});
    try testing.expect(anyFatal(make(&m, "{\"prompt\":\"p\",\"completion\":\"c\",\"label\":\"sports\"}", &room).faults));
    // A label that says something else is no such mark.
    m = detect(&.{ "question", "answer", "label" }, "{\"question\":\"q\",\"answer\":\"a\",\"label\":\"sports\"}");
    try testing.expect(m.form == .instruction);
    // What the ready recipe "Questions to SQL" makes.
    m = detect(&.{ "business", "tables", "question", "query" }, "{\"business\":\"b\",\"tables\":\"t\",\"question\":\"q\",\"query\":\"s\"}");
    try testing.expect(m.form == .instruction and m.missing() == null);
    try testing.expectEqualStrings("question", m.get(.instruction).?);
    try testing.expectEqualStrings("tables", m.get(.input).?);
    try testing.expectEqualStrings("query", m.get(.output).?);

    // Two texts that belong together, with a wrong one where there is one.
    m = detect(&.{ "query", "positive", "negative" }, "{\"query\":\"q\",\"positive\":\"p\",\"negative\":\"n\"}");
    try testing.expect(m.form == .pairs and m.missing() == null);
    try expectMade(&m, "{\"query\":\"q\",\"positive\":[\"p\",\"o\"],\"negative\":null}", "{\"anchor\":\"q\",\"positive\":\"p\"}", &.{});
    try expectMade(&m, "{\"query\":\"q\",\"positive\":\"p\",\"negative\":\"n\"}", "{\"anchor\":\"q\",\"positive\":\"p\",\"negative\":\"n\"}", &.{});
    try testing.expect(anyFatal(make(&m, "{\"query\":\" \",\"positive\":\"p\"}", &room).faults));
    m = suggest(.pairs, &.{ "question", "answer" }, "{\"question\":\"q\",\"answer\":\"a\"}");
    try testing.expect(m.missing() == null and m.as(.instruction).missing() == null);

    // A text and the right option.
    const made = "{\"type\":\"noul\",\"state\":{\"a\":1},\"instructions\":\"i?\",\"answer\":true}";
    m = detect(&.{ "type", "state", "instructions", "answer" }, made);
    try testing.expect(m.form == .decision and m.missing() == null);
    try expectMade(&m, made, "{\"state\":{\"a\":1},\"answer\":true,\"instructions\":\"i?\",\"type\":\"noul\"}", &.{});
    // Any table with a text and a label only when it is asked for.
    const classes = "{\"text\":\"t\",\"label\":\"sports\",\"options\":\"sports; news \\\"n\\\";\"}";
    try testing.expect(detect(&.{ "text", "label", "options" }, classes).form != .decision);
    m = suggest(.decision, &.{ "text", "label", "options" }, classes);
    try testing.expect(m.missing() == null);
    try expectMade(&m, classes, "{\"state\":\"t\",\"answer\":\"sports\",\"criteria\":[\"sports\",\"news \\\"n\\\"\"]}", &.{});
    try expectMade(&m, "{\"text\":\"t\",\"label\":3,\"options\":null}", "{\"state\":\"t\",\"answer\":3}", &.{});
    try testing.expect(anyFatal(make(&m, "{\"text\":\"t\",\"label\":\"\"}", &room).faults));
    try testing.expectEqualStrings("text", m.as(.text).get(.text).?);
    try testing.expectEqualStrings("label", m.as(.instruction).as(.decision).get(.right).?);

    // Pictures: a column of their own, or between the words.
    const look = "{\"image\":\"a.png\",\"question\":\"q\",\"answer\":\"a\"}";
    m = detect(&.{ "image", "question", "answer" }, look);
    try testing.expect(m.form == .chat and m.missing() == null and hasPictures(&m, look));
    try expectMade(&m, look, "{\"messages\":[{\"role\":\"user\",\"content\":\"q\"},{\"role\":\"assistant\",\"content\":\"a\"}],\"images\":[\"a.png\"]}", &.{});
    try expectMade(&m, "{\"image\":null,\"question\":\"q\",\"answer\":\"a\"}", "{\"messages\":[{\"role\":\"user\",\"content\":\"q\"},{\"role\":\"assistant\",\"content\":\"a\"}],\"images\":[]}", &.{});
    try testing.expect(!hasPictures(&m, "{\"image\":null}") and m.as(.instruction).missing() == null);
    try testing.expect(detect(&.{ "image", "question", "answer" }, "{\"image\":\"none\",\"question\":\"q\",\"answer\":\"a\"}").form == .instruction);
    const beside = "{\"images\":[{\"bytes\":\"data:image/png;base64," ++ "A" ** 300 ++ "\",\"path\":null}],\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image\"}]},{\"role\":\"assistant\",\"content\":\"a\"}]}";
    m = detect(&.{ "images", "messages" }, beside);
    try testing.expect(m.get(.messages) != null and m.get(.pictures) != null);
    m.set(.pictures, null);
    try testing.expect(hasPictures(&m, beside));
    const less = short(beside, &room).?;
    try testing.expect(rows.valid(less) and std.mem.indexOf(u8, less, "A...\"") != null and std.mem.endsWith(u8, less, "\"content\":\"a\"}]}"));
    try testing.expect(short(beside, room[0..40]) == null);

    m = detect(&.{"line"}, "{\"line\":\"x\"}");
    try testing.expect(m.form == .text and m.missing() == null);
    m = detect(&.{ "a", "b" }, "{\"a\":\"x\"}");
    try testing.expect(m.missing() != null);
    m.set(.instruction, "a");
    m.set(.output, "a");
    try testing.expect(m.get(.instruction) == null and m.partOf("a") == .output);
    var small: [12]u8 = undefined;
    try testing.expect(make(&m, "{\"a\":\"x\"}", &small).faults.contains(.too_long));
    var r: Report = .{};
    r.add(5, .initMany(&.{ .empty_answer, .empty_question }));
    r.add(6, .initMany(&.{.empty_question}));
    try testing.expectEqual([_]u64{ 2, 1, 2, 5 }, [_]u64{ r.rows, r.left_out, r.counts[@backingInt(Fault.empty_question)], r.first[@backingInt(Fault.empty_question)] });
}
