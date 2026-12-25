//! A recipe: steps with their settings, and what joins them. Lines between
//! steps are not stored; they follow from the settings, the fields used in
//! texts, and each step's "after" list, so the picture and the recipe can
//! never say different things.
//!
//! Every edit is all or nothing: when memory runs out half way the recipe
//! goes back to what it was. Undo keeps whole states in a fixed ring.
//!
//! A secret setting holds the NAME of a key in the studio's secret store,
//! never the key. Exports leave even the names out.
const std = @import("std");
const json = @import("json_pull");
const rows = @import("rows.sig");
const steps = @import("steps.sig");
const template = @import("template.sig");

pub const Value = rows.Value;
pub const Kind = steps.Kind;
pub const Port = steps.Port;

pub const version = 1;
pub const name_max = 64;
pub const max_undo = 256;

pub const Error = error{
    /// No room for more steps.
    TooManySteps,
    /// No room for more text.
    TextFull,
    BadName,
    NameTaken,
};

pub const Step = struct {
    kind: Kind,
    name_buf: [name_max]u8 = undefined,
    name_len: u8 = 0,
    /// Settings, as a JSON object in the recipe's text.
    at: u32 = 0,
    len: u32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    /// 0: the usual size.
    w: f32 = 0,
    h: f32 = 0,
    /// Stays the same for as long as the recipe is open.
    id: u32 = 0,

    pub fn name(s: *const Step) []const u8 {
        return s.name_buf[0..s.name_len];
    }
    fn setName(s: *Step, n: []const u8) void {
        @memcpy(s.name_buf[0..n.len], n);
        s.name_len = @intCast(n.len);
    }
};

pub const Memory = struct {
    steps: []Step,
    text: []u8,
    /// As large as `text`.
    spare: []u8,
    /// For undo; empty: no undo. Several times the size of the saved recipe.
    history: []u8 = &.{},
};
pub fn Storage(max_steps: usize, text: usize, history: usize) type {
    return struct {
        steps: [max_steps]Step = undefined,
        text: [text]u8 = undefined,
        spare: [text]u8 = undefined,
        history: [history]u8 = undefined,
        pub fn memory(s: *@This()) Memory {
            return .{ .steps = &s.steps, .text = &s.text, .spare = &s.spare, .history = &s.history };
        }
    };
}

pub const Why = enum {
    /// A setting that names the other step.
    setting,
    /// A field used in a text.
    reference,
    /// The list of steps to wait for.
    after,
};
pub const Link = struct { from: u16, to: u16, port: Port, why: Why };

/// A field used by a step.
pub const Use = struct {
    /// The setting it stands in.
    field: []const u8,
    name: []const u8,
    member: []const u8,
    /// Place in the text.
    at: usize,
};

const Snap = struct { at: u32, len: u32 };

pub const Recipe = struct {
    mem: Memory,
    n: usize = 0,
    used: usize = 0,
    next_id: u32 = 1,
    title_buf: [120]u8 = undefined,
    title_len: u8 = 0,
    /// Lines run from top to bottom instead of left to right.
    vertical: bool = false,
    /// Goes up with every change.
    revision: u32 = 0,
    snaps: [max_undo]Snap = undefined,
    n_snaps: usize = 0,
    /// Which of them the recipe is now.
    at: usize = 0,
    last_tag: u64 = 0,
    /// Of the last import that failed.
    trouble: Trouble = .{},

    pub const Trouble = struct {
        /// Which step, when it is one.
        step: ?usize = null,
        text: []const u8 = "",
        /// Settings of the file that no step here knows; they were left out.
        ignored: usize = 0,
    };

    pub fn init(r: *Recipe, mem: Memory) void {
        r.* = .{ .mem = mem };
        r.snapshot(0) catch {};
    }
    pub fn all(r: *const Recipe) []Step {
        return r.mem.steps[0..r.n];
    }
    pub fn title(r: *const Recipe) []const u8 {
        return r.title_buf[0..r.title_len];
    }
    pub fn setTitle(r: *Recipe, t: []const u8) Error!void {
        const s = rows.cut(std.mem.trim(u8, t, " \t\r\n"), r.title_buf.len);
        if (s.len == 0) return error.BadName;
        @memcpy(r.title_buf[0..s.len], s);
        r.title_len = @intCast(s.len);
        try r.commit(1);
    }

    pub fn find(r: *const Recipe, name: []const u8) ?usize {
        if (name.len == 0) return null;
        for (r.all(), 0..) |*s, i| if (std.mem.eql(u8, s.name(), name)) return i;
        return null;
    }
    pub fn byId(r: *const Recipe, id: u32) ?usize {
        for (r.all(), 0..) |*s, i| if (s.id == id) return i;
        return null;
    }
    pub fn source(r: *const Recipe) ?usize {
        for (r.all(), 0..) |*s, i| if (s.kind.isSource()) return i;
        return null;
    }

    // ── Settings ────────────────────────────────────────────────────────────

    pub fn settings(r: *const Recipe, i: usize) []const u8 {
        const s = &r.mem.steps[i];
        return if (s.len == 0) "{}" else r.mem.text[s.at..][0..s.len];
    }
    /// The setting, or what it is when nobody set it.
    pub fn get(r: *const Recipe, i: usize, key: []const u8) Value {
        const v = rows.get(r.settings(i), key);
        if (v.kind() != .missing) return v;
        const f = r.mem.steps[i].kind.info().field(key) orelse return .{};
        return .{ .raw = f.default };
    }
    /// A text setting, without its escapes.
    pub fn text(r: *const Recipe, i: usize, key: []const u8, arena: *rows.Arena) error{TextFull}![]const u8 {
        const v = r.get(i, key);
        return if (v.kind() == .string) arena.string(v) else "";
    }
    pub fn number(r: *const Recipe, i: usize, key: []const u8) f64 {
        return r.get(i, key).float() orelse 0;
    }
    /// A whole number within the limits of its field.
    pub fn integer(r: *const Recipe, i: usize, key: []const u8) u64 {
        const f = r.mem.steps[i].kind.info().field(key).?;
        const x = std.math.clamp(r.number(i, key), @max(0, f.min), @min(1e15, f.max));
        return @trunc(x);
    }
    pub fn flag(r: *const Recipe, i: usize, key: []const u8) bool {
        return r.get(i, key).boolean() orelse false;
    }
    /// The step that a setting names.
    pub fn target(r: *const Recipe, i: usize, key: []const u8) ?usize {
        const e = r.get(i, key).escaped() orelse return null;
        return r.find(e); // (names have no escapes)
    }

    /// `raw`: one JSON value. The same tag twice in a row (typing) is one
    /// step of undo.
    pub fn set(r: *Recipe, i: usize, key: []const u8, raw: []const u8) Error!void {
        std.debug.assert(rows.valid(raw) and r.mem.steps[i].kind.info().field(key) != null);
        const was = r.providerType(i);
        r.put(i, key, raw) catch |err| return r.back(err);
        if (r.mem.steps[i].kind == .provider and !std.mem.eql(u8, &was, &r.providerType(i))) {
            // Names of models mean nothing at another provider.
            for (r.all(), 0..) |s, k| if (s.kind == .model and r.target(k, "provider") == i) r.put(k, "model", "\"\"") catch |err| return r.back(err);
        }
        try r.commit(std.hash.Wyhash.hash(r.mem.steps[i].id, key));
    }
    pub fn setText(r: *Recipe, i: usize, key: []const u8, s: []const u8) Error!void {
        r.putText(i, key, s) catch |err| return r.back(err);
        try r.commit(std.hash.Wyhash.hash(r.mem.steps[i].id, key));
    }
    fn providerType(r: *const Recipe, i: usize) [10]u8 {
        var b: [10]u8 = @splat(0);
        if (r.mem.steps[i].kind == .provider) if (r.get(i, "type").escaped()) |e| @memcpy(b[0..@min(10, e.len)], e[0..@min(10, e.len)]);
        // (moving between two outside kinds keeps the names)
        if (b[0] == 'a') b = "openai\x00\x00\x00\x00".*;
        return b;
    }

    fn put(r: *Recipe, i: usize, key: []const u8, raw: []const u8) Error!void {
        var w = json.Writer.init(r.mem.spare);
        w.beginObject();
        var it = (Value{ .raw = r.settings(i) }).members();
        while (it.next()) |m| if (!rows.keyIs(m.key, key)) rows.rawField(&w, m.key, m.value.raw);
        w.key(key);
        w.raw(raw);
        w.endObject();
        if (w.overflow) return error.TextFull;
        try r.store(i, w.bytes());
    }
    fn putText(r: *Recipe, i: usize, key: []const u8, s: []const u8) Error!void {
        var w = json.Writer.init(r.mem.spare);
        w.beginObject();
        w.key(key);
        w.string(s);
        var it = (Value{ .raw = r.settings(i) }).members();
        while (it.next()) |m| if (!rows.keyIs(m.key, key)) rows.rawField(&w, m.key, m.value.raw);
        w.endObject();
        if (w.overflow) return error.TextFull;
        try r.store(i, w.bytes());
    }
    /// `bytes` may stand in `spare`.
    fn store(r: *Recipe, i: usize, bytes: []const u8) Error!void {
        const s = &r.mem.steps[i];
        if (bytes.len <= s.len) {
            std.mem.copyForwards(u8, r.mem.text[s.at..][0..bytes.len], bytes);
            s.len = @intCast(bytes.len);
            return;
        }
        s.len = 0;
        if (bytes.len > r.mem.text.len - r.used) {
            r.squeeze();
            if (bytes.len > r.mem.text.len - r.used) return error.TextFull;
        }
        std.mem.copyForwards(u8, r.mem.text[r.used..][0..bytes.len], bytes);
        s.at = @intCast(r.used);
        s.len = @intCast(bytes.len);
        r.used += bytes.len;
    }
    /// Close the gaps old settings left, lowest first.
    fn squeeze(r: *Recipe) void {
        var to: usize = 0;
        var from: usize = 0;
        while (true) {
            var best: ?*Step = null;
            for (r.all()) |*s| if (s.len > 0 and s.at >= from and (best == null or s.at < best.?.at)) {
                best = s;
            };
            const s = best orelse break;
            from = s.at + s.len;
            std.mem.copyForwards(u8, r.mem.text[to..][0..s.len], r.mem.text[s.at..][0..s.len]);
            s.at = @intCast(to);
            to += s.len;
        }
        r.used = to;
    }

    // ── Steps ───────────────────────────────────────────────────────────────

    /// A new step with a name of its own. A recipe has one source: a new one
    /// takes the place of the old.
    pub fn add(r: *Recipe, kind: Kind, x: f32, y: f32) Error!usize {
        if (kind.isSource()) if (r.source()) |old| {
            const s = &r.mem.steps[old];
            s.kind = kind;
            s.len = 0;
            var b: [name_max]u8 = undefined;
            const name = r.unique(kind.info().stem, old, &b);
            r.follow(old, name) catch |err| return r.back(err);
            s.setName(name);
            try r.commit(0);
            return old;
        };
        const i = r.append(kind, x, y) catch |err| return r.back(err);
        try r.commit(0);
        return i;
    }
    fn append(r: *Recipe, kind: Kind, x: f32, y: f32) Error!usize {
        if (r.n == r.mem.steps.len) return error.TooManySteps;
        var b: [name_max]u8 = undefined;
        const name = r.unique(kind.info().stem, null, &b);
        const s = &r.mem.steps[r.n];
        s.* = .{ .kind = kind, .x = x, .y = y, .id = r.next_id };
        s.setName(name);
        r.next_id += 1;
        r.n += 1;
        return r.n - 1;
    }

    /// `stem`, or with the next free number.
    pub fn unique(r: *const Recipe, stem: []const u8, except: ?usize, out: *[name_max]u8) []const u8 {
        var base = stem;
        while (base.len > 1 and std.ascii.isDigit(base[base.len - 1])) base = base[0 .. base.len - 1];
        base = std.mem.trimEnd(u8, base[0..@min(base.len, name_max - 8)], "_");
        if (base.len == 0) base = "step";
        var k: usize = 1;
        while (true) : (k += 1) {
            const name = if (k == 1) std.fmt.bufPrint(out, "{s}", .{base}) catch unreachable else std.fmt.bufPrint(out, "{s}_{d}", .{ base, k }) catch unreachable;
            if (r.find(name)) |at| if (at != except) continue;
            if (!r.isColumn(name) and !reserved(name)) return name;
        }
    }

    /// A column that the source brings.
    pub fn isColumn(r: *const Recipe, name: []const u8) bool {
        const s = r.source() orelse return false;
        return listHas(r.get(s, "columns"), name);
    }

    /// Everything that used the old name uses the new one.
    pub fn rename(r: *Recipe, i: usize, name: []const u8) Error!void {
        if (std.mem.eql(u8, name, r.mem.steps[i].name())) return;
        if (!goodName(name)) return error.BadName;
        if (r.find(name) != null or r.isColumn(name)) return error.NameTaken;
        var b: [name_max]u8 = undefined;
        @memcpy(b[0..name.len], name);
        r.follow(i, b[0..name.len]) catch |err| return r.back(err);
        r.mem.steps[i].setName(b[0..name.len]);
        try r.commit(0);
    }
    fn follow(r: *Recipe, i: usize, to: []const u8) Error!void {
        var b: [name_max]u8 = undefined;
        const from = std.fmt.bufPrint(&b, "{s}", .{r.mem.steps[i].name()}) catch unreachable;
        if (std.mem.eql(u8, from, to)) return;
        for (0..r.n) |k| {
            const info = r.mem.steps[k].kind.info();
            var changed = false;
            var w = json.Writer.init(r.mem.spare);
            w.beginObject();
            var it = (Value{ .raw = r.settings(k) }).members();
            while (it.next()) |m| {
                const f = fieldOf(info, m.key) orelse continue;
                w.key(f.key);
                // The new value is made well behind what is written so far.
                const third = (r.mem.spare.len - w.len) / 3;
                if (f.kind == .json and !std.mem.eql(u8, f.key, "layout")) w.raw(m.value.raw) else {
                    var free: rows.Arena = .{ .buf = r.mem.spare[w.len + 2 * third ..] };
                    var part = json.Writer.init(r.mem.spare[w.len + third ..][0..third]);
                    try renamed(&part, f.kind, f.key, m.value, from, to, &free);
                    if (part.overflow) return error.TextFull;
                    changed = changed or !std.mem.eql(u8, part.bytes(), m.value.raw);
                    w.raw(part.bytes());
                }
            }
            w.endObject();
            if (w.overflow) return error.TextFull;
            if (changed) try r.store(k, w.bytes());
        }
    }

    /// Take steps away. What pointed to them is cleared; fields used in
    /// texts stay and are reported by the check.
    pub fn remove(r: *Recipe, which: []const usize) Error!void {
        for (which) |i| {
            var b: [name_max]u8 = undefined;
            const name = std.fmt.bufPrint(&b, "{s}", .{r.mem.steps[i].name()}) catch unreachable;
            for (0..r.n) |k| {
                const info = r.mem.steps[k].kind.info();
                for (info.fields) |f| if (f.kind == .step and r.target(k, f.key) == i) {
                    r.put(k, f.key, "\"\"") catch |err| return r.back(err);
                };
                if (info.field("after") != null and listHas(r.get(k, "after"), name)) r.listChange(k, name, false) catch |err| return r.back(err);
            }
        }
        var to: usize = 0;
        for (0..r.n) |i| {
            if (std.mem.findScalar(usize, which, i) != null) continue;
            r.mem.steps[to] = r.mem.steps[i];
            to += 1;
        }
        r.n = to;
        try r.commit(0);
    }

    /// Copies of steps, a little to the side. Lines among them are copied;
    /// lines from others are kept. `out` tells where the copies are.
    pub fn duplicate(r: *Recipe, which: []const usize, out: []usize) Error![]usize {
        var n: usize = 0;
        const first = r.n;
        for (which) |i| {
            if (r.mem.steps[i].kind.isSource()) continue;
            const was = r.mem.steps[i];
            if (r.n == r.mem.steps.len or n == out.len) return r.back(error.TooManySteps);
            var b: [name_max]u8 = undefined;
            const name = r.unique(was.name(), null, &b);
            const s = &r.mem.steps[r.n];
            s.* = was;
            s.setName(name);
            s.id = r.next_id;
            s.x += 40;
            s.y += 40;
            s.len = 0;
            r.next_id += 1;
            r.n += 1;
            std.mem.copyForwards(u8, r.mem.spare[0..was.len], r.mem.text[was.at..][0..was.len]);
            r.store(r.n - 1, r.mem.spare[0..was.len]) catch |err| return r.back(err);
            out[n] = r.n - 1;
            n += 1;
        }
        // Among the copies, old names become the copies' names.
        var k: usize = 0;
        for (which) |i| {
            if (r.mem.steps[i].kind.isSource()) continue;
            r.followAmong(first, r.mem.steps[i], r.mem.steps[out[k]].name()) catch |err| return r.back(err);
            k += 1;
        }
        try r.commit(0);
        return out[0..n];
    }
    fn followAmong(r: *Recipe, first: usize, was: Step, to: []const u8) Error!void {
        // The same walk over a recipe that holds only the copies.
        var part = r.*;
        part.mem.steps = r.mem.steps[first..r.n];
        part.n = r.n - first;
        if (part.n == 0) return;
        // (squeezing would lose the others' texts)
        r.squeeze();
        part.used = r.used;
        var b: [name_max]u8 = undefined;
        const name = std.fmt.bufPrint(&b, "{s}", .{to}) catch unreachable;
        for (0..part.n) |k| if (std.mem.eql(u8, part.mem.steps[k].name(), name)) {
            const keep = part.mem.steps[k];
            part.mem.steps[k].setName(was.name());
            defer {
                part.mem.steps[k].name_buf = keep.name_buf;
                part.mem.steps[k].name_len = keep.name_len;
            }
            if (part.mem.text.len - part.used < part.used) return error.TextFull;
            try part.follow(k, name);
            r.used = part.used;
            return;
        };
    }

    /// Ends of a drag: several calls with one tag are one undo.
    pub fn place(r: *Recipe, i: usize, x: f32, y: f32) void {
        r.mem.steps[i].x = @round(std.math.clamp(x, -1e6, 1e6));
        r.mem.steps[i].y = @round(std.math.clamp(y, -1e6, 1e6));
        r.revision +%= 1;
    }
    /// After `place` or a change of size.
    pub fn placed(r: *Recipe) Error!void {
        try r.commit(0);
    }
    pub fn setVertical(r: *Recipe, on: bool) Error!void {
        r.vertical = on;
        try r.commit(0);
    }

    // ── Lines ───────────────────────────────────────────────────────────────

    /// The fields a step's texts use. Names stand in `arena`.
    pub fn uses(r: *const Recipe, i: usize, arena: *rows.Arena, out: []Use) error{TextFull}![]Use {
        var n: usize = 0;
        for (r.mem.steps[i].kind.info().fields) |f| {
            const v = r.get(i, f.key);
            switch (f.kind) {
                .template => n += try usesIn(try arena.string(v), f.key, false, out[n..]),
                .condition => n += try usesIn(try arena.string(v), f.key, true, out[n..]),
                .rules => {
                    var it = v.items();
                    while (it.next()) |x| n += try usesIn(try arena.string(x.get("when")), f.key, true, out[n..]);
                },
                .json => if (std.mem.eql(u8, f.key, "layout")) {
                    const t = try arena.string(v);
                    if (rows.valid(t)) n += try usesInLayout(.{ .raw = t }, f.key, arena, out[n..]);
                },
                else => {},
            }
        }
        return out[0..n];
    }

    /// All lines, each pair once for a port.
    pub fn links(r: *const Recipe, arena: *rows.Arena, out: []Link) error{TextFull}![]Link {
        var n: usize = 0;
        const src = r.source();
        for (0..r.n) |i| {
            const first = n;
            for (r.mem.steps[i].kind.info().fields) |f| if (f.kind == .step) {
                const from = r.target(i, f.key) orelse continue;
                if (from == i) continue;
                n = try addLink(out, first, n, .{ .from = @intCast(from), .to = @intCast(i), .port = r.mem.steps[from].kind.info().output orelse continue, .why = .setting });
            };
            const mark = arena.len;
            var b: [512]Use = undefined;
            for (try r.uses(i, arena, &b)) |u| {
                const from = r.find(u.name) orelse if (r.isColumn(u.name)) src.? else continue;
                if (from == i or r.mem.steps[from].kind.info().output != .data) continue;
                n = try addLink(out, first, n, .{ .from = @intCast(from), .to = @intCast(i), .port = .data, .why = .reference });
            }
            arena.len = mark;
            // A step that looks at pictures of the source uses it too.
            const picture = r.get(i, "image");
            if (picture.kind() == .string and !picture.is("") and src != null) n = try addLink(out, first, n, .{ .from = @intCast(src.?), .to = @intCast(i), .port = .data, .why = .reference });
            var it = r.get(i, "after").items();
            while (it.next()) |v| {
                const from = r.find(v.escaped() orelse continue) orelse continue;
                if (from == i or r.mem.steps[from].kind.info().output != .data) continue;
                n = try addLink(out, first, n, .{ .from = @intCast(from), .to = @intCast(i), .port = .data, .why = .after });
            }
        }
        return out[0..n];
    }

    /// Joins two steps the way that makes sense for them. Returns why not,
    /// when it cannot be. `work`: for looking through the lines there are.
    pub fn connect(r: *Recipe, from: usize, to: usize, work: *Work) Error!?[]const u8 {
        if (from == to) return "A step cannot be joined to itself.";
        const a = r.mem.steps[from].kind;
        const b = r.mem.steps[to].kind;
        if (steps.refuse(a, b)) |why| return why;
        if (try r.reaches(to, from, work)) return "This would make a circle.";
        var nb: [name_max + 2]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "\"{s}\"", .{r.mem.steps[from].name()}) catch unreachable;
        const in = b.info().input(a.info().output.?).?;
        if (!std.mem.eql(u8, in.field, "after")) {
            if (b == .subcategory) if (r.target(to, in.field)) |old| if (old != from) return "This step has a category. Take that line away first.";
            if (b == .check_python and !std.mem.eql(u8, r.get(from, "language").escaped() orelse "", "python")) return "This check is for Python; that step writes another language.";
            const other = if (b == .model) r.target(to, "provider") else null;
            r.put(to, in.field, name) catch |err| return r.back(err);
            // Between this app and a service, names of models do not carry over.
            if (other) |o| if (std.mem.eql(u8, r.get(o, "type").raw, "\"local\"") != std.mem.eql(u8, r.get(from, "type").raw, "\"local\"")) r.put(to, "model", "\"\"") catch |err| return r.back(err);
        } else if ((b == .formula or b == .ai_image) and !a.isSource() and !a.isCheck()) {
            // The new line is a field at the end of the text.
            const key = if (b == .formula) "text" else "prompt";
            const v = r.get(to, key).escaped() orelse "";
            var w: std.Io.Writer = .fixed(r.mem.spare);
            w.print("\"{s}{s}{{{{ {s} }}}}\"", .{ v, if (v.len == 0) "" else " ", r.mem.steps[from].name() }) catch return error.TextFull;
            // `put` writes to spare: go through the text's end instead.
            const raw = w.buffered();
            if (raw.len > r.mem.text.len - r.used) r.squeeze();
            if (raw.len > r.mem.text.len - r.used) return error.TextFull;
            const kept = r.mem.text[r.used..][0..raw.len];
            @memcpy(kept, raw);
            const used = r.used;
            r.used += raw.len;
            r.put(to, key, kept) catch |err| return r.back(err);
            if (r.used == used + raw.len and r.mem.steps[to].at < used) r.used = used;
        } else r.listChange(to, name[1 .. name.len - 1], true) catch |err| return r.back(err);
        try r.commit(0);
        return null;
    }

    /// Takes a line away; says why not when it stands in a text.
    pub fn disconnect(r: *Recipe, link: Link) Error!?[]const u8 {
        var done = false;
        for (r.mem.steps[link.to].kind.info().fields) |f| if (f.kind == .step and r.target(link.to, f.key) == link.from) {
            r.put(link.to, f.key, "\"\"") catch |err| return r.back(err);
            done = true;
        };
        var b: [name_max]u8 = undefined;
        const name = std.fmt.bufPrint(&b, "{s}", .{r.mem.steps[link.from].name()}) catch unreachable;
        if (listHas(r.get(link.to, "after"), name)) {
            r.listChange(link.to, name, false) catch |err| return r.back(err);
            done = true;
        }
        if (done) try r.commit(0);
        return if (link.why == .reference) "A text of this step uses the field. Take it out there." else null;
    }

    fn listChange(r: *Recipe, i: usize, name: []const u8, on: bool) Error!void {
        // The new list first, at the end of the text; then into the step.
        const old = r.get(i, "after");
        if (on and listHas(old, name)) return;
        if (r.mem.text.len - r.used < old.raw.len + name.len + 8) r.squeeze();
        var w = json.Writer.init(r.mem.text[r.used..]);
        w.beginArray();
        var it = r.get(i, "after").items();
        while (it.next()) |v| if (!v.is(name)) w.raw(v.raw);
        if (on) w.string(name);
        w.endArray();
        if (w.overflow) return error.TextFull;
        const used = r.used;
        r.used += w.len;
        try r.put(i, "after", w.bytes());
        if (r.mem.steps[i].at < used and r.used == used + w.len) r.used = used;
    }

    fn reaches(r: *const Recipe, from: usize, to: usize, work: *Work) Error!bool {
        work.arena.len = 0;
        const all_links = try r.links(&work.arena, work.links);
        var seen: [Work.max]bool = @splat(false);
        seen[from] = true;
        // At most as many rounds as steps; most often two or three.
        while (true) {
            var more = false;
            for (all_links) |l| if (seen[l.from] and !seen[l.to]) {
                seen[l.to] = true;
                more = true;
            };
            if (seen[to]) return true;
            if (!more) return false;
        }
    }

    // ── Undo ────────────────────────────────────────────────────────────────

    pub fn canUndo(r: *const Recipe) bool {
        return r.at > 0;
    }
    pub fn canRedo(r: *const Recipe) bool {
        return r.at + 1 < r.n_snaps;
    }
    pub fn undo(r: *Recipe) void {
        if (r.canUndo()) r.go(r.at - 1);
    }
    pub fn redo(r: *Recipe) void {
        if (r.canRedo()) r.go(r.at + 1);
    }
    /// The next change is an undo step of its own.
    pub fn pause(r: *Recipe) void {
        r.last_tag = 0;
    }
    fn go(r: *Recipe, to: usize) void {
        const s = r.snaps[to];
        r.load(r.mem.history[s.at..][0..s.len]) catch unreachable; // it was written here
        r.at = to;
        r.last_tag = 0;
        r.revision +%= 1;
    }
    fn back(r: *Recipe, err: Error) Error {
        if (r.n_snaps > 0) r.go(r.at);
        return err;
    }
    fn commit(r: *Recipe, tag: u64) Error!void {
        r.revision +%= 1;
        r.snapshot(tag) catch |err| return r.back(err);
    }
    fn snapshot(r: *Recipe, tag: u64) Error!void {
        const h = r.mem.history;
        if (h.len == 0) return;
        const together = tag != 0 and tag == r.last_tag and r.at > 0;
        r.last_tag = tag;
        var n = if (r.n_snaps == 0) 0 else r.at + @as(usize, if (together) 0 else 1);
        // Written behind the last kept; the oldest make room.
        while (true) {
            const from: usize = if (n == 0) 0 else r.snaps[n - 1].at + r.snaps[n - 1].len;
            if (n < max_undo) {
                var w = json.Writer.init(h[from..]);
                r.write(&w, .undo);
                if (!w.overflow) {
                    r.snaps[n] = .{ .at = @intCast(from), .len = @intCast(w.len) };
                    r.n_snaps = n + 1;
                    r.at = n;
                    return;
                }
                if (n <= 1) {
                    // It has no room beside one other state. What was
                    // overwritten behind `from` is gone; the state before is not.
                    r.n_snaps = n;
                    r.at = n -| 1;
                    return error.TextFull;
                }
            }
            const cut_n = @max(1, n / 4);
            const cut_at = r.snaps[cut_n].at;
            const end = r.snaps[n - 1].at + r.snaps[n - 1].len;
            std.mem.copyForwards(u8, h[0 .. end - cut_at], h[cut_at..end]);
            for (cut_n..n) |i| r.snaps[i - cut_n] = .{ .at = r.snaps[i].at - cut_at, .len = r.snaps[i].len };
            n -= cut_n;
        }
    }

    // ── The file ────────────────────────────────────────────────────────────

    const Purpose = enum { undo, save, share };

    fn write(r: *const Recipe, w: *json.Writer, purpose: Purpose) void {
        w.beginObject();
        w.field("format", "sbai-recipe");
        w.key("version");
        w.int(version);
        w.field("name", r.title());
        w.key("vertical");
        w.boolean(r.vertical);
        w.key("steps");
        w.beginArray();
        for (r.all(), 0..) |*s, i| {
            w.beginObject();
            w.field("name", s.name());
            w.field("kind", @tagName(s.kind));
            for ([_][]const u8{ "x", "y", "w", "h" }, [_]f32{ s.x, s.y, s.w, s.h }) |k, v| {
                if (v == 0) continue;
                w.key(k);
                w.int(@as(i64, @round(v)));
            }
            if (purpose == .undo) {
                w.key("id");
                w.int(s.id);
            }
            w.key("settings");
            if (purpose != .share) w.raw(r.settings(i)) else share(w, s.kind.info(), r.settings(i));
            w.endObject();
        }
        w.endArray();
        w.endObject();
    }

    /// For the studio's own files.
    pub fn save(r: *const Recipe, out: []u8) error{TextFull}![]const u8 {
        var w = json.Writer.init(out);
        r.write(&w, .save);
        return if (w.overflow) error.TextFull else w.bytes();
    }
    /// For others: without keys, headers, the environment of tools, and
    /// places on this computer.
    pub fn exportText(r: *const Recipe, out: []u8) error{TextFull}![]const u8 {
        var w = json.Writer.init(out);
        r.write(&w, .share);
        return if (w.overflow) error.TextFull else w.bytes();
    }

    /// Replace this recipe with a saved one. One step of undo. On an error
    /// nothing changed and `trouble` tells why.
    pub fn import(r: *Recipe, file: []const u8) (Error || error{BadFile})!void {
        r.trouble = .{};
        r.load(file) catch |err| {
            const t = r.trouble;
            if (r.n_snaps > 0) r.go(r.at);
            r.trouble = t;
            return err;
        };
        const t = r.trouble;
        // Nothing in the file is trusted to have good references: only their
        // form is made sure of here; `validate` says the rest.
        try r.commit(0);
        r.trouble = t;
    }
    fn bad(r: *Recipe, step: ?usize, s: []const u8) error{BadFile} {
        r.trouble.step = step;
        r.trouble.text = s;
        return error.BadFile;
    }

    fn load(r: *Recipe, file: []const u8) (Error || error{BadFile})!void {
        if (!rows.valid(file)) return r.bad(null, "This is not JSON.");
        const f = Value.of(file);
        if (!f.get("format").is("sbai-recipe")) return r.bad(null, "This is not a recipe of this app.");
        const v = f.get("version").int(u32) orelse return r.bad(null, "This is not a recipe of this app.");
        if (v > version) return r.bad(null, "This recipe was made by a newer version of the app.");
        var named: rows.Arena = .{ .buf = &r.title_buf };
        r.title_len = 0;
        r.title_len = @intCast((named.string(f.get("name")) catch return r.bad(null, "The name is too long.")).len);
        r.vertical = f.get("vertical").boolean() orelse false;
        r.n = 0;
        r.used = 0;
        var it = f.get("steps").items();
        while (it.next()) |x| {
            const i = r.n;
            if (i == r.mem.steps.len) return error.TooManySteps;
            const kind = steps.kindOf(x.get("kind").escaped() orelse "") orelse return r.bad(i, "This kind of step is not known here.");
            const name = x.get("name").escaped() orelse "";
            if (!goodName(name)) return r.bad(i, "The step has no usable name.");
            if (r.find(name) != null) return r.bad(i, "Two steps have the same name.");
            if (kind.isSource() and r.source() != null) return r.bad(i, "There is more than one source.");
            const s = &r.mem.steps[i];
            s.* = .{ .kind = kind, .id = x.get("id").int(u32) orelse r.next_id };
            s.setName(name);
            r.next_id = @max(r.next_id, s.id +| 1);
            inline for (.{ "x", "y", "w", "h" }) |k| @field(s, k) = @floatCast(std.math.clamp(x.get(k).float() orelse 0, -1e6, 1e6));
            r.n += 1;
            // Only settings that the step knows, of the right kind.
            const info = kind.info();
            const free = r.mem.text[r.used..];
            var w = json.Writer.init(free);
            w.beginObject();
            var m = x.get("settings").members();
            while (m.next()) |e| {
                const field = fieldOf(info, e.key) orelse {
                    r.trouble.ignored += 1;
                    continue;
                };
                if (!fits(field.kind, e.value)) return r.bad(i, field.label);
                w.key(field.key);
                w.raw(e.value.raw);
            }
            w.endObject();
            if (w.overflow) return error.TextFull;
            s.at = @intCast(r.used);
            s.len = @intCast(w.len);
            r.used += w.len;
        }
    }
};

/// Memory for looking through lines.
pub const Work = struct {
    pub const max = 1024;
    links: []Link,
    arena: rows.Arena,
};

/// Steps in the order they run: what others need comes first, else as they
/// stand in the recipe. Null when there is a circle; `out` then holds only
/// the steps outside of it.
pub fn order(n: usize, links: []const Link, out: []u16) struct { list: []u16, circle: bool } {
    var waits: [Work.max]u16 = @splat(0);
    for (links) |l| waits[l.to] += 1;
    var done: [Work.max]bool = @splat(false);
    var k: usize = 0;
    while (k < n) {
        const i = for (0..n) |i| {
            if (!done[i] and waits[i] == 0) break i;
        } else break;
        done[i] = true;
        out[k] = @intCast(i);
        k += 1;
        for (links) |l| if (l.from == i) {
            waits[l.to] -= 1;
        };
    }
    return .{ .list = out[0..k], .circle = k < n };
}

fn addLink(out: []Link, first: usize, n: usize, l: Link) error{TextFull}!usize {
    for (out[first..n]) |o| if (o.from == l.from and o.port == l.port) return n;
    if (n == out.len) return error.TextFull;
    out[n] = l;
    return n + 1;
}

fn usesIn(s: []const u8, field: []const u8, condition: bool, out: []Use) error{TextFull}!usize {
    var refs: [128]template.Ref = undefined;
    var p: template.Problem = .{};
    const got = template.references(s, condition, &refs, &p) catch return 0;
    if (got.len > out.len) return error.TextFull;
    for (got, out[0..got.len]) |g, *o| o.* = .{ .field = field, .name = g.name, .member = g.member, .at = g.at };
    return got.len;
}
fn usesInLayout(v: Value, field: []const u8, arena: *rows.Arena, out: []Use) error{TextFull}!usize {
    var n: usize = 0;
    switch (v.kind()) {
        .string => return usesIn(try arena.string(v), field, false, out),
        .list => {
            var it = v.items();
            while (it.next()) |x| n += try usesInLayout(x, field, arena, out[n..]);
        },
        .object => {
            var it = v.members();
            while (it.next()) |x| n += try usesInLayout(x.value, field, arena, out[n..]);
        },
        else => {},
    }
    return n;
}

/// One setting with a name replaced.
fn renamed(w: *json.Writer, kind: steps.FieldKind, key: []const u8, v: Value, from: []const u8, to: []const u8, free: *rows.Arena) error{TextFull}!void {
    switch (kind) {
        .step => if (v.is(from)) w.string(to) else w.raw(v.raw),
        .names => if (v.kind() != .list or std.mem.eql(u8, key, "columns") or std.mem.eql(u8, key, "repositories") or std.mem.eql(u8, key, "allow")) w.raw(v.raw) else {
            w.beginArray();
            var it = v.items();
            while (it.next()) |x| if (x.is(from)) w.string(to) else w.raw(x.raw);
            w.endArray();
        },
        .template, .condition => try renamedText(w, v, kind == .condition, from, to, free),
        .rules => {
            w.beginArray();
            var it = v.items();
            while (it.next()) |x| {
                w.beginObject();
                var m = x.members();
                while (m.next()) |e| {
                    if (!rows.keyIs(e.key, "when")) {
                        rows.rawField(w, e.key, e.value.raw);
                        continue;
                    }
                    w.key("when");
                    try renamedText(w, e.value, true, from, to, free);
                }
                w.endObject();
            }
            w.endArray();
        },
        .json => {
            const t = try free.string(v);
            if (!rows.valid(t)) return w.raw(v.raw);
            // The layout is JSON inside of a text.
            var inner = json.Writer.init(free.buf[free.len..][0 .. (free.buf.len - free.len) / 2]);
            const mark = free.len;
            free.len += inner.buf.len;
            try renamedLayout(&inner, .{ .raw = t }, from, to, free);
            if (inner.overflow) return error.TextFull;
            // Spaces the user typed are kept when nothing changed.
            var same: rows.Arena = .{ .buf = free.buf[free.len..] };
            var plain = json.Writer.init(same.buf);
            try renamedLayout(&plain, .{ .raw = t }, from, from, @constCast(&rows.Arena{ .buf = same.buf[same.buf.len / 2 ..] }));
            if (std.mem.eql(u8, plain.bytes(), inner.bytes())) w.raw(v.raw) else w.string(inner.bytes());
            free.len = mark;
        },
        else => w.raw(v.raw),
    }
}
fn renamedText(w: *json.Writer, v: Value, condition: bool, from: []const u8, to: []const u8, free: *rows.Arena) error{TextFull}!void {
    if (v.kind() != .string) return w.raw(v.raw);
    const mark = free.len;
    defer free.len = mark;
    const t = try free.string(v);
    const got = try template.rename(t, condition, from, to, free.buf[free.len..]);
    if (std.mem.eql(u8, got, t)) w.raw(v.raw) else w.string(got);
}
fn renamedLayout(w: *json.Writer, v: Value, from: []const u8, to: []const u8, free: *rows.Arena) error{TextFull}!void {
    switch (v.kind()) {
        .string => try renamedText(w, v, false, from, to, free),
        .list => {
            w.beginArray();
            var it = v.items();
            while (it.next()) |x| try renamedLayout(w, x, from, to, free);
            w.endArray();
        },
        .object => {
            w.beginObject();
            var it = v.members();
            while (it.next()) |x| {
                var b: [256]u8 = undefined;
                w.key(json.unescape(x.key, &b) orelse return error.TextFull);
                try renamedLayout(w, x.value, from, to, free);
            }
            w.endObject();
        },
        else => w.raw(v.raw),
    }
}

/// Settings without what must stay here.
fn share(w: *json.Writer, info: *const steps.Info, settings: []const u8) void {
    w.beginObject();
    var it = (Value{ .raw = settings }).members();
    while (it.next()) |m| {
        const f = fieldOf(info, m.key) orelse continue;
        if (f.kind == .secret or f.kind == .file or f.kind == .files or std.mem.eql(u8, f.key, "headers")) continue;
        // (an address can carry a name and password)
        if (std.mem.eql(u8, f.key, "address") and std.mem.findScalar(u8, m.value.raw, '@') != null) continue;
        w.key(f.key);
        if (f.kind != .servers) {
            w.raw(m.value.raw);
            continue;
        }
        w.beginArray();
        var s = m.value.items();
        while (s.next()) |x| {
            w.beginObject();
            var e = x.members();
            while (e.next()) |y| for ([_][]const u8{ "name", "command", "args", "url", "sse" }) |k| if (rows.keyIs(y.key, k)) rows.rawField(w, y.key, y.value.raw);
            // The names of what the server wants, so that they can be filled in.
            w.key("env");
            w.beginArray();
            var v = x.get("env").items();
            while (v.next()) |y| {
                w.beginObject();
                w.key("name");
                w.raw(if (y.get("name").kind() == .string) y.get("name").raw else "\"\"");
                w.endObject();
            }
            w.endArray();
            w.endObject();
        }
        w.endArray();
    }
    w.endObject();
}

fn fieldOf(info: *const steps.Info, escaped: []const u8) ?*const steps.Field {
    for (info.fields) |*f| if (rows.keyIs(escaped, f.key)) return f;
    return null;
}
fn fits(kind: steps.FieldKind, v: Value) bool {
    const k = v.kind();
    return switch (kind) {
        .integer, .number => k == .number,
        .flag => k == .boolean,
        .names, .files, .weights, .rules, .rubrics, .servers => k == .list,
        .branches => k == .object,
        else => k == .string,
    };
}

pub fn listHas(list: Value, name: []const u8) bool {
    var it = list.items();
    while (it.next()) |v| if (v.escaped()) |e| if (rows.keyIs(e, name)) return true;
    return false;
}

fn reserved(name: []const u8) bool {
    for ([_][]const u8{ "row", "loop", "true", "false", "True", "False", "none", "None", "null", "not", "and", "or", "in", "is", "if", "else" }) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}
/// Letters, digits and "_"; not a word of the template language.
pub fn goodName(name: []const u8) bool {
    if (name.len == 0 or name.len > name_max or std.ascii.isDigit(name[0]) or reserved(name)) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

const testing = std.testing;
const T = struct {
    var mem: Storage(40, 1 << 16, 1 << 18) = undefined;
    var r: Recipe = undefined;
    var links: [200]Link = undefined;
    var text: [1 << 16]u8 = undefined;
    var work: Work = undefined;
    fn new() void {
        r.init(mem.memory());
        work = .{ .links = &links, .arena = .{ .buf = &text } };
    }
    fn get(i: usize, key: []const u8) []const u8 {
        return r.get(i, key).raw;
    }
};

test "recipe: connecting fills in settings, and renaming follows" {
    T.new();
    const r = &T.r;
    const cat = try r.add(.category, 0, 0);
    const sub = try r.add(.subcategory, 0, 0);
    const cat2 = try r.add(.category, 0, 0);
    const p = try r.add(.provider, 0, 0);
    const m = try r.add(.model, 0, 0);
    const ai = try r.add(.ai_code, 0, 0);
    const f = try r.add(.formula, 0, 0);
    const c = try r.add(.check_python, 0, 0);
    const end = try r.add(.shape, 0, 0);
    try testing.expectEqualStrings("category_2", r.all()[cat2].name());
    try testing.expectEqual(null, try r.connect(cat, sub, &T.work));
    try testing.expect((try r.connect(cat2, sub, &T.work)) != null);
    try testing.expect((try r.connect(p, ai, &T.work)) != null);
    try testing.expect((try r.connect(ai, ai, &T.work)) != null);
    for ([_][2]usize{ .{ p, m }, .{ m, ai }, .{ cat, f }, .{ sub, f }, .{ f, ai }, .{ ai, c } }) |x| try testing.expectEqual(null, try r.connect(x[0], x[1], &T.work));
    try testing.expectEqualStrings("\"{{ category }} {{ subcategory }}\"", T.get(f, "text"));
    try testing.expectEqualStrings("\"code\"", T.get(c, "target"));
    try testing.expectEqualStrings("[\"formula\"]", T.get(ai, "after"));
    try testing.expect(std.mem.find(u8, (try r.connect(ai, f, &T.work)).?, "circle") != null);
    try r.setText(ai, "prompt", "Write {{ formula | upper }} about \"{{ category }}\"");
    try r.setText(end, "layout", "{ \"q\": \"{{ category | default(\\\"x\\\") }}\", \"n\": [1, \"{{code}}\"] }");
    try r.set(cat2, "rules", "[{\"when\":\"category == 'category'\",\"values\":[{\"value\":\"a\"}]}]");
    try testing.expectError(error.NameTaken, r.rename(cat, "code"));
    try testing.expectError(error.BadName, r.rename(cat, "a b"));
    try testing.expectError(error.BadName, r.rename(cat, "loop"));
    try r.rename(cat, "topic");
    try testing.expectEqualStrings("\"{{ topic }} {{ subcategory }}\"", T.get(f, "text"));
    try testing.expectEqualStrings("\"topic\"", T.get(sub, "parent"));
    try testing.expectEqualStrings("\"Write {{ formula | upper }} about \\\"{{ topic }}\\\"\"", T.get(ai, "prompt"));
    try testing.expectEqualStrings("[{\"when\":\"topic == 'category'\",\"values\":[{\"value\":\"a\"}]}]", T.get(cat2, "rules"));
    var b: [256]u8 = undefined;
    var a: rows.Arena = .{ .buf = &b };
    try testing.expectEqualStrings("{\"q\":\"{{ topic | default(\\\"x\\\") }}\",\"n\":[1,\"{{code}}\"]}", try r.text(end, "layout", &a));

    T.work.arena.len = 0;
    const l = try r.links(&T.work.arena, &T.links);
    var out: [40]u16 = undefined;
    const o = order(r.n, l, &out);
    try testing.expect(!o.circle and o.list.len == r.n);
    for (l) |x| try testing.expect(std.mem.findScalar(u16, o.list, x.from).? < std.mem.findScalar(u16, o.list, x.to).?);
    // Model names do not follow to another kind of provider.
    try r.setText(m, "model", "some-model");
    try r.set(p, "type", "\"openai\"");
    try testing.expectEqualStrings("\"\"", T.get(m, "model"));
    // A line that stands in a text cannot simply be cut.
    try testing.expect((try r.disconnect(.{ .from = @intCast(cat), .to = @intCast(f), .port = .data, .why = .reference })) != null);
    try testing.expectEqual(null, try r.disconnect(.{ .from = @intCast(m), .to = @intCast(ai), .port = .model, .why = .setting }));
    try testing.expectEqual(null, r.target(ai, "model"));
    var copies: [4]usize = undefined;
    const got = try r.duplicate(&.{ cat, sub }, &copies);
    try testing.expectEqualStrings("\"topic_2\"", T.get(got[1], "parent"));
    try r.remove(&.{ cat, got[0] });
    try testing.expectEqualStrings("\"\"", T.get(r.find("subcategory").?, "parent"));
}

test "recipe: undo, redo, and edits that do not fit" {
    T.new();
    const r = &T.r;
    var b: [1 << 14]u8 = undefined;
    const i = try r.add(.ai_text, 10, 20);
    r.place(i, 5.4, 7);
    try r.placed();
    for ("Hello", 1..) |_, n| try r.setText(i, "prompt", "Hello"[0..n]);
    try r.setText(i, "system", "s");
    r.undo();
    try testing.expectEqualStrings("\"Hello\"", T.get(0, "prompt"));
    try testing.expectEqualStrings("\"\"", T.get(0, "system"));
    r.undo();
    try testing.expectEqualStrings("\"\"", T.get(0, "prompt"));
    try testing.expectEqual(@as(f32, 5), r.all()[0].x);
    r.undo();
    try testing.expectEqual(@as(f32, 10), r.all()[0].x);
    r.redo();
    r.redo();
    r.redo();
    try testing.expect(!r.canRedo());
    try testing.expectEqualStrings("\"s\"", T.get(0, "system"));
    r.undo();
    _ = try r.add(.note, 0, 0);
    try testing.expect(!r.canRedo());
    // Hundreds of large states: the oldest go, the newest stay.
    @memset(&b, 'x');
    for (0..300) |k| {
        r.pause();
        try r.setText(0, "prompt", b[0 .. 4000 + k]);
    }
    try testing.expect(r.at > 20 and r.at < 80);
    r.undo();
    try testing.expectEqual(@as(usize, 4298 + 2), T.get(0, "prompt").len);
    // Too much for the text: nothing changes.
    const huge = T.text[0 .. T.text.len - 100];
    @memset(huge, 'y');
    try testing.expectError(error.TextFull, r.setText(1, "text", huge));
    try testing.expectEqual(@as(usize, 4300), T.get(0, "prompt").len);
    try testing.expectEqualStrings("\"\"", T.get(1, "text"));
}

test "recipe: the file, and what an export leaves out" {
    T.new();
    const r = &T.r;
    try r.setTitle("  My \"first\" ");
    const p = try r.add(.provider, 0, 0);
    try r.set(p, "key", "\"SECRET\"");
    try r.set(p, "headers", "\"{\\\"X\\\":\\\"SECRET\\\"}\"");
    try r.set(p, "address", "\"https://a:SECRET@b.test\"");
    const t = try r.add(.tools, 100, -50);
    try r.set(t, "servers", "[{\"name\":\"s\",\"command\":\"run\",\"env\":[{\"name\":\"TOKEN\",\"secret\":\"SECRET\"}],\"key\":\"SECRET\"}]");
    const s = try r.add(.source_file, 0, 0);
    try r.set(s, "path", "\"C:\\\\SECRET\"");
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    const shared = try r.exportText(&a);
    try testing.expect(std.mem.find(u8, shared, "SECRET") == null and std.mem.find(u8, shared, "TOKEN") != null);
    const saved = try r.save(&a);
    try testing.expect(std.mem.find(u8, saved, "SECRET") != null);
    T.new();
    try r.import(saved);
    try testing.expectEqualStrings(saved, try r.save(&b));
    try testing.expectEqualStrings("My \"first\"", r.title());
    // A new source takes the place of the old one.
    _ = try r.add(.source_hub, 0, 0);
    try testing.expectEqual(@as(usize, 3), r.n);

    for ([_][]const u8{
        "{",                                                                                                                       "{\"format\":\"x\"}",
        "{\"format\":\"sbai-recipe\",\"version\":2}",                                                                              "{\"format\":\"sbai-recipe\",\"version\":1,\"steps\":[{\"kind\":\"magic\",\"name\":\"a\"}]}",
        "{\"format\":\"sbai-recipe\",\"version\":1,\"steps\":[{\"kind\":\"note\",\"name\":\"a\"},{\"kind\":\"note\",\"name\":\"a\"}]}", "{\"format\":\"sbai-recipe\",\"version\":1,\"steps\":[{\"kind\":\"note\",\"name\":\"a\",\"settings\":{\"text\":5}}]}",
    }) |f| {
        try testing.expectError(error.BadFile, r.import(f));
        try testing.expect(r.trouble.text.len > 3);
        try testing.expectEqual(@as(usize, 3), r.n);
    }
    try r.import("{\"format\":\"sbai-recipe\",\"version\":1,\"steps\":[{\"kind\":\"note\",\"name\":\"a\",\"settings\":{\"shine\":5,\"text\":\"t\"}}]}");
    try testing.expectEqual(@as(usize, 1), r.trouble.ignored);
    r.undo();
    try testing.expectEqual(@as(usize, 3), r.n);
}
