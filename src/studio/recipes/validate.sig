//! What is wrong with a recipe, step by step and field by field, before
//! anything is spent on running it.
const std = @import("std");
const rows = @import("rows.sig");
const steps = @import("steps.sig");
const recipe = @import("recipe.sig");
const template = @import("template.sig");
const when = @import("when.sig");
const sample = @import("sample.sig");
const people = @import("people.sig");
const checks = @import("checks.sig");
const Recipe = recipe.Recipe;
const Value = rows.Value;

pub const Level = enum { fault, warning };
pub const Issue = struct {
    level: Level,
    /// Null: the recipe as a whole.
    step: ?u16,
    /// The setting; empty: the step.
    field: []const u8,
    /// Place in a text setting, when it is there.
    at: ?u32 = null,
    buf: [220]u8 = undefined,
    len: u8 = 0,

    pub fn text(i: *const Issue) []const u8 {
        return i.buf[0..i.len];
    }
};

/// What the app can do at this moment. A reason is a sentence for the user;
/// null: it works.
pub const Have = struct {
    text: ?[]const u8 = null,
    picture: ?[]const u8 = null,
    tools: ?[]const u8 = null,
    python: ?[]const u8 = null,
};

pub const Report = struct {
    list: []Issue,
    n: usize = 0,
    faults: usize = 0,
    warnings: usize = 0,

    /// Those that found no place are counted, not listed.
    pub fn issues(r: *const Report) []const Issue {
        return r.list[0..r.n];
    }
    fn add(r: *Report, level: Level, step: ?usize, field: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (level == .fault) r.faults += 1 else r.warnings += 1;
        if (r.n == r.list.len) return;
        const i = &r.list[r.n];
        i.* = .{ .level = level, .step = if (step) |s| @intCast(s) else null, .field = field };
        var w: std.Io.Writer = .fixed(&i.buf);
        w.print(fmt, args) catch {};
        i.len = @intCast(rows.cut(w.buffered(), i.buf.len).len);
        r.n += 1;
    }
    fn place(r: *Report, at: usize) void {
        if (r.n > 0) r.list[r.n - 1].at = @intCast(at);
    }
};

/// Look at everything. `work.arena` must hold the texts of one step.
pub fn validate(r: *const Recipe, have: Have, work: *recipe.Work, list: []Issue) error{TextFull}!Report {
    var out: Report = .{ .list = list };
    const o = &out;
    var makers: usize = 0;
    var shown: usize = 0;
    var shape: ?usize = null;
    for (r.all(), 0..) |*s, i| {
        if (s.kind.makesColumn()) {
            makers += 1;
            if (!r.flag(i, "hide")) shown += 1;
        }
        if (s.kind == .shape) {
            if (shape != null) o.add(.fault, i, "", "There is another final shape. Only one can be last.", .{});
            shape = shape orelse i;
        }
    }
    const src = r.source();
    if (makers == 0 and src == null) o.add(.fault, null, "", "The recipe makes nothing yet. Add a source or a generated field.", .{}) else if (shown == 0 and src == null) o.add(.fault, null, "", "Every column is left out of the result.", .{});
    if (src == null) for (r.all()) |*s| if (s.kind.isAi() and makers == 1) {
        o.add(.warning, null, "", "There is no source or generated field before the AI steps, so all rows start from the same prompt.", .{});
        break;
    };

    work.arena.len = 0;
    const links = try r.links(&work.arena, work.links);
    for (r.all(), 0..) |*s, i| {
        work.arena.len = 0;
        try fields(r, i, o, &work.arena);
        try special(r, i, have, o, &work.arena);
        if (s.kind == .note) continue;
        var in = false;
        var any = false;
        for (links) |l| {
            if (l.from == i or l.to == i) any = true;
            if (l.to == i and l.port == .data) in = true;
        }
        if (s.kind.isAi() and !in and makers + @intFromBool(src != null) > 1) {
            o.add(.warning, i, "prompt", "This step uses no field, so every row gets the same prompt.", .{});
        } else if (!any and r.n > 1 and !s.kind.isSource() and !(s.kind == .shape)) {
            o.add(.warning, i, "", "This step is not joined to any other.", .{});
        }
    }
    var order_buf: [recipe.Work.max]u16 = undefined;
    const got = recipe.order(r.n, links, &order_buf);
    if (got.circle) for (0..r.n) |i| if (std.mem.findScalar(u16, got.list, @intCast(i)) == null) {
        o.add(.fault, i, "", "This step waits for itself in a circle.", .{});
    };
    return out;
}

fn fields(r: *const Recipe, i: usize, o: *Report, arena: *rows.Arena) error{TextFull}!void {
    const s = &r.all()[i];
    for (s.kind.info().fields) |*f| {
        const mark = arena.len;
        defer arena.len = mark;
        const v = r.get(i, f.key);
        if (f.required and empty(v)) {
            o.add(.fault, i, f.key, "{s}: this is needed.", .{f.label});
            continue;
        }
        switch (f.kind) {
            .integer, .number => {
                const x = v.float() orelse {
                    o.add(.fault, i, f.key, "{s}: this is not a number.", .{f.label});
                    continue;
                };
                if (x < f.min or x > f.max) {
                    if (std.math.isInf(f.max)) o.add(.fault, i, f.key, "{s}: at least {d}.", .{ f.label, f.min }) else o.add(.fault, i, f.key, "{s}: from {d} to {d}.", .{ f.label, f.min, f.max });
                } else if (f.kind == .integer and x != @trunc(x)) o.add(.fault, i, f.key, "{s}: a whole number is needed.", .{f.label});
            },
            .choice => {
                const known = for (f.choices) |c| {
                    if (v.is(c.id)) break true;
                } else false;
                if (!known) o.add(.fault, i, f.key, "{s}: this choice is not known.", .{f.label});
            },
            .step => if (!empty(v)) {
                const t = r.target(i, f.key) orelse {
                    o.add(.fault, i, f.key, "{s}: there is no step \"{s}\".", .{ f.label, v.escaped() orelse "" });
                    continue;
                };
                if (std.mem.findScalar(steps.Kind, f.of, r.all()[t].kind) == null) o.add(.fault, i, f.key, "{s}: \"{s}\" is not a step of the right kind.", .{ f.label, r.all()[t].name() });
            },
            .names => if (std.mem.eql(u8, f.key, "after")) {
                var it = v.items();
                while (it.next()) |x| if (r.find(x.escaped() orelse "") == null) o.add(.warning, i, f.key, "It waits for \"{s}\", which is not there.", .{x.escaped() orelse ""});
            },
            .json => {
                const t = std.mem.trim(u8, try arena.string(v), " \r\n\t");
                if (t.len == 0 and !f.required) continue;
                if (!rows.valid(t)) o.add(.fault, i, f.key, "{s}: this is not valid JSON.", .{f.label}) else if (t[0] != '{') o.add(.fault, i, f.key, "{s}: this must be an object in {{ }}.", .{f.label});
            },
            .template, .condition => try grammar(r, i, f, try arena.string(v), f.kind == .condition, o),
            .rules => {
                var it = v.items();
                while (it.next()) |x| {
                    try grammar(r, i, f, try arena.string(x.get("when")), true, o);
                    weights(x.get("values"), i, f, 1, o);
                }
            },
            .weights => weights(v, i, f, 2, o),
            else => {},
        }
        if (f.kind == .json and std.mem.eql(u8, f.key, "layout")) {
            const t = try arena.string(v);
            if (rows.valid(t)) try layout(r, i, f, .{ .raw = t }, arena, o);
        }
    }
}

fn layout(r: *const Recipe, i: usize, f: *const steps.Field, v: Value, arena: *rows.Arena, o: *Report) error{TextFull}!void {
    switch (v.kind()) {
        .string => try grammar(r, i, f, try arena.string(v), false, o),
        .list => {
            var it = v.items();
            while (it.next()) |x| try layout(r, i, f, x, arena, o);
        },
        .object => {
            var it = v.members();
            while (it.next()) |x| try layout(r, i, f, x.value, arena, o);
        },
        else => {},
    }
}

fn grammar(r: *const Recipe, i: usize, f: *const steps.Field, s: []const u8, condition: bool, o: *Report) error{TextFull}!void {
    if (condition and std.mem.trim(u8, s, " ").len == 0) return o.add(.fault, i, f.key, "{s}: a condition is empty.", .{f.label});
    var refs: [128]template.Ref = undefined;
    var p: template.Problem = .{};
    const got = template.references(s, condition, &refs, &p) catch |err| {
        o.add(.fault, i, f.key, "{s}: {s}", .{ f.label, if (err == error.Bad) p.text else "The text is too long or uses too many fields." });
        return o.place(p.at);
    };
    for (got) |g| {
        const from = r.find(g.name) orelse {
            if (r.isColumn(g.name)) continue;
            // Columns are not known before the source was read.
            const src = r.source();
            if (src != null and !someItem(r.get(src.?, "columns"))) o.add(.warning, i, f.key, "\"{s}\" is no step. If it is a column of the source, load the source's columns to be sure.", .{g.name}) else o.add(.fault, i, f.key, "There is no field \"{s}\".", .{g.name});
            o.place(g.at);
            continue;
        };
        const k = r.all()[from].kind;
        if (from == i) {
            o.add(.fault, i, f.key, "A step cannot use its own value.", .{});
        } else if (!k.makesColumn()) {
            o.add(.fault, i, f.key, "\"{s}\" has no value to use.", .{g.name});
        } else if (k == .person and g.member.len > 0) {
            const known = for (people.fields) |x| {
                if (std.mem.eql(u8, x, g.member)) break true;
            } else false;
            if (known) continue;
            o.add(.fault, i, f.key, "A made-up person has no \"{s}\".", .{g.member});
        } else continue;
        o.place(g.at);
    }
}

fn weights(v: Value, i: usize, f: *const steps.Field, least: usize, o: *Report) void {
    var n: usize = 0;
    var with: usize = 0;
    var sum: f64 = 0;
    var it = v.items();
    while (it.next()) |x| : (n += 1) {
        const w = x.get("weight");
        with += @intFromBool(w.kind() == .number);
        if (w.kind() == .number and !((w.float() orelse -1) >= 0)) return o.add(.fault, i, f.key, "{s}: a weight cannot be below 0.", .{f.label});
        sum += sample.weight(x);
        const value = x.get("value");
        if (value.kind() == .missing or value.kind() == .object or value.kind() == .list or value.is("")) return o.add(.fault, i, f.key, "{s}: value {d} is empty.", .{ f.label, n + 1 });
        // The same twice is most often a slip.
        var before = v.items();
        for (0..n) |_| if (std.mem.eql(u8, before.next().?.get("value").raw, value.raw)) return o.add(.warning, i, f.key, "{s}: {s} is there twice.", .{ f.label, rows.cut(value.raw, 60) });
    }
    if (n < least) return o.add(.fault, i, f.key, "{s}: at least {d} are needed.", .{ f.label, least });
    if (with != 0 and with != n) return o.add(.fault, i, f.key, "{s}: give a weight to all values or to none.", .{f.label});
    if (sum <= 0) o.add(.fault, i, f.key, "{s}: one weight must be above 0.", .{f.label});
}

fn special(r: *const Recipe, i: usize, have: Have, o: *Report, arena: *rows.Arena) error{TextFull}!void {
    const kind = r.all()[i].kind;
    if (kind.isSource()) {
        if (r.get(i, "select").is("range") and r.number(i, "first") > r.number(i, "last")) o.add(.fault, i, "last", "The last row comes before the first.", .{});
        if (r.get(i, "select").is("part") and r.number(i, "part") > r.number(i, "parts")) o.add(.fault, i, "part", "There are not so many parts.", .{});
        var it = r.get(i, "columns").items();
        while (it.next()) |c| if (r.find(c.escaped() orelse "")) |k| o.add(.fault, k, "", "The source has a column \"{s}\" too. Rename this step.", .{c.escaped().?});
    }
    if (kind.isAi()) {
        const need = if (kind == .ai_image) have.picture else have.text;
        if (need) |why| o.add(.fault, i, "", "{s}", .{why});
        if (r.target(i, "model")) |m| if (r.all()[m].kind == .model and r.get(m, "use").is("image") != (kind == .ai_image)) o.add(.fault, i, "model", "{s}", .{if (kind == .ai_image) "This model makes text, not pictures." else "This model makes pictures, not text."});
        if (kind != .ai_image) {
            const column = r.get(i, "image");
            if (!empty(column)) if (r.source()) |src| {
                if (someItem(r.get(src, "columns")) and !r.isColumn(column.escaped() orelse "")) o.add(.fault, i, "image", "The source has no column \"{s}\".", .{column.escaped() orelse ""});
            } else o.add(.fault, i, "image", "There is no source with pictures.", .{});
            if (r.target(i, "tools") != null) if (have.tools) |why| o.add(.fault, i, "tools", "{s}", .{why});
            // Extra columns have names of their own.
            for ([_][]const u8{ "_trace", "_reasoning" }, [_]bool{ !r.get(i, "trace").is("none"), r.flag(i, "reasoning") }) |end, on| {
                var b: [recipe.name_max + 12]u8 = undefined;
                const name = std.fmt.bufPrint(&b, "{s}{s}", .{ r.all()[i].name(), end }) catch unreachable;
                if (on and (r.find(name) != null or r.isColumn(name))) o.add(.fault, i, "", "This step makes the column \"{s}\", but there is one already.", .{name});
            }
        }
    }
    switch (kind) {
        .source_hub => if (!@import("studio_services").hub.validRepoId(try arena.string(r.get(i, "dataset"))) and !empty(r.get(i, "dataset"))) o.add(.fault, i, "dataset", "Dataset: write it as owner/name.", .{}),
        .source_documents => if (r.number(i, "overlap") >= r.number(i, "size")) o.add(.fault, i, "overlap", "The overlap must be smaller than a piece.", .{}) else if (r.number(i, "overlap") * 4 > r.number(i, "size")) o.add(.warning, i, "overlap", "An overlap of more than a quarter of a piece is made a quarter.", .{}),
        .source_github => {
            if (!r.flag(i, "issues") and !r.flag(i, "pulls") and !r.flag(i, "commits")) o.add(.fault, i, "issues", "Choose issues, pull requests or commits.", .{});
            var it = r.get(i, "repositories").items();
            while (it.next()) |x| {
                const mark = arena.len;
                defer arena.len = mark;
                const t = try arena.string(x);
                if (repository(t) == null) o.add(.fault, i, "repositories", "\"{s}\" is not a repository. Write owner/name.", .{rows.cut(t, 80)});
            }
        },
        .subcategory => if (r.target(i, "parent")) |p| if (r.all()[p].kind == .category) {
            try covered(r, i, r.get(p, "values"), arena, o);
            var it = r.get(p, "rules").items();
            while (it.next()) |x| try covered(r, i, x.get("values"), arena, o);
        },
        .number => {
            if (r.number(i, "low") >= r.number(i, "high")) o.add(.fault, i, "high", "The upper end must be above the lower.", .{}) else if (r.get(i, "convert").is("integer") and @ceil(r.number(i, "low")) > @floor(r.number(i, "high"))) o.add(.fault, i, "high", "There is no whole number in this range.", .{});
        },
        .bell => if (!(r.number(i, "deviation") > 0)) o.add(.fault, i, "deviation", "The spread must be above 0.", .{}),
        .date => {
            const a = when.parse(r.get(i, "start").escaped() orelse "");
            const b = when.parse(r.get(i, "end").escaped() orelse "");
            if (a == null) o.add(.fault, i, "start", "From: write a date as 2024-01-31.", .{});
            if (b == null) o.add(.fault, i, "end", "To: write a date as 2024-01-31.", .{});
            if (a != null and b != null and a.? >= b.?) o.add(.fault, i, "end", "The end must be after the start.", .{});
        },
        .offset => if (r.number(i, "least") > r.number(i, "most")) o.add(.fault, i, "most", "The most must not be below the least.", .{}),
        .person => if (r.number(i, "age_from") > r.number(i, "age_to")) o.add(.fault, i, "age_to", "The upper age is below the lower.", .{}),
        .provider => if (!r.get(i, "type").is("local")) {
            const t = try arena.string(r.get(i, "address"));
            const secure = std.mem.startsWith(u8, t, "https://");
            const plain = std.mem.startsWith(u8, t, "http://");
            if (t.len == 0) o.add(.fault, i, "address", "Address: this is needed.", .{}) else if (!secure and !plain) o.add(.fault, i, "address", "The address must begin with https:// or http://.", .{}) else {
                const host = t[@as(usize, if (secure) 8 else 7)..];
                if (std.mem.findScalar(u8, host[0 .. std.mem.findScalar(u8, host, '/') orelse host.len], '@') != null) o.add(.fault, i, "address", "Put the key into its own field, not into the address.", .{});
                const here = std.mem.startsWith(u8, host, "localhost") or std.mem.startsWith(u8, host, "127.0.0.1") or std.mem.startsWith(u8, host, "[::1]");
                if (plain and !here) o.add(.warning, i, "address", "The key and all prompts go to this address without encryption.", .{});
            }
        },
        .tools => {
            var n: usize = 0;
            var it = r.get(i, "servers").items();
            while (it.next()) |x| : (n += 1) {
                const name = x.get("name").escaped() orelse "";
                if (name.len == 0) o.add(.fault, i, "servers", "Server {d} has no name.", .{n + 1});
                if (empty(x.get("command")) and empty(x.get("url"))) o.add(.fault, i, "servers", "Server {d} needs a command or an address.", .{n + 1});
                var before = r.get(i, "servers").items();
                for (0..n) |_| if (name.len > 0 and before.next().?.get("name").is(name)) o.add(.fault, i, "servers", "Two servers are called \"{s}\".", .{name});
            }
        },
        .ai_score => {
            var n: usize = 0;
            var it = r.get(i, "rubrics").items();
            while (it.next()) |x| : (n += 1) {
                const name = x.get("name").escaped() orelse "";
                if (!recipe.goodName(name)) o.add(.fault, i, "rubrics", "Mark {d} needs a name of letters, digits and _.", .{n + 1});
                if (empty(x.get("description"))) o.add(.fault, i, "rubrics", "Mark {d} needs a description.", .{n + 1});
                var before = r.get(i, "rubrics").items();
                for (0..n) |_| if (name.len > 0 and before.next().?.get("name").is(name)) o.add(.fault, i, "rubrics", "Two marks are called \"{s}\".", .{name});
                var options: usize = 0;
                var all = x.get("options").items();
                while (all.next()) |y| : (options += 1) if (empty(y.get("value")) or empty(y.get("meaning"))) {
                    o.add(.fault, i, "rubrics", "Mark {d}: every option needs a value and a meaning.", .{n + 1});
                    break;
                };
                if (options < 2) o.add(.fault, i, "rubrics", "Mark {d} needs at least two options.", .{n + 1});
            }
        },
        .check_python => {
            if (have.python) |why| o.add(.fault, i, "", "{s}", .{why});
            try language(r, i, "python", "Python", o);
        },
        .check_sql => try language(r, i, "sql", "SQL", o),
        .check_js => {
            if (!r.get(i, "mode").is("syntax")) o.add(.fault, i, "mode", "{s}", .{checks.no_style});
            if (r.target(i, "target")) |t| if (r.all()[t].kind == .ai_code and r.get(t, "language").is("typescript")) return o.add(.fault, i, "target", "{s}", .{checks.no_typescript});
            try language(r, i, "javascript", "JavaScript", o);
        },
        else => {},
    }
}

fn language(r: *const Recipe, i: usize, want: []const u8, label: []const u8, o: *Report) error{TextFull}!void {
    const t = r.target(i, "target") orelse return;
    if (r.all()[t].kind != .ai_code) return;
    if (!std.mem.startsWith(u8, r.get(t, "language").escaped() orelse "", want)) o.add(.fault, i, "target", "The step that is checked writes another language than {s}.", .{label});
}

fn covered(r: *const Recipe, i: usize, values: Value, arena: *rows.Arena, o: *Report) error{TextFull}!void {
    var it = values.items();
    while (it.next()) |x| {
        const mark = arena.len;
        defer arena.len = mark;
        const name = try rows.plain(x.get("value"), arena);
        if (!someItem(rows.get(r.get(i, "values").raw, name))) o.add(.fault, i, "values", "There are no values for \"{s}\".", .{rows.cut(name, 80)});
    }
}

/// owner/name out of what people paste. Null when it is not a repository.
pub fn repository(s: []const u8) ?[]const u8 {
    var t = std.mem.trim(u8, s, " \t\r\n");
    for ([_][]const u8{ "https://", "http://", "www.", "github.com/", "git@github.com:" }) |p| if (std.mem.startsWith(u8, t, p)) {
        t = t[p.len..];
    };
    const slash = std.mem.findScalar(u8, t, '/') orelse return null;
    const end = std.mem.findAnyPos(u8, t, slash + 1, "/?#") orelse t.len;
    t = t[0..end];
    if (std.mem.endsWith(u8, t, ".git")) t = t[0 .. t.len - 4];
    if (slash == 0 or t.len <= slash + 1 or t.len > 140) return null;
    for (t, 0..) |c, i| if (i != slash and !std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_.", c) == null) return null;
    if (std.mem.find(u8, t, "..") != null) return null;
    return t;
}

fn empty(v: Value) bool {
    return switch (v.kind()) {
        .missing, .null_ => true,
        .string => std.mem.trim(u8, v.escaped().?, " ").len == 0,
        .list => !someItem(v),
        .object => blk: {
            var it = v.members();
            break :blk it.next() == null;
        },
        else => false,
    };
}
fn someItem(list: Value) bool {
    var it = list.items();
    return it.next() != null;
}

const testing = std.testing;
const T = struct {
    var mem: recipe.Storage(20, 1 << 15, 0) = undefined;
    var r: Recipe = undefined;
    var links: [64]recipe.Link = undefined;
    var text: [1 << 15]u8 = undefined;
    var issues: [32]Issue = undefined;
    fn run(have: Have) !Report {
        var work: recipe.Work = .{ .links = &links, .arena = .{ .buf = &text } };
        return validate(&r, have, &work, &issues);
    }
    fn expect(step: []const u8, field: []const u8, part: []const u8) !void {
        const got = try run(.{ .python = "No Python here." });
        for (got.issues()) |*i| {
            const name = if (i.step) |s| r.all()[s].name() else "";
            if (std.mem.eql(u8, name, step) and std.mem.eql(u8, i.field, field) and std.mem.find(u8, i.text(), part) != null) return;
        }
        for (got.issues()) |*i| std.debug.print("{s}.{s}: {s}\n", .{ if (i.step) |s| r.all()[s].name() else "-", i.field, i.text() });
        std.debug.print("missing: {s}.{s}: {s}\n", .{ step, field, part });
        return error.TestUnexpectedResult;
    }
};

test "validate: faults name the step and the field" {
    const r = &T.r;
    r.init(T.mem.memory());
    try T.expect("", "", "makes nothing");
    const c = try r.add(.category, 0, 0);
    try T.expect("category", "values", "needed");
    try r.set(c, "values", "[{\"value\":\"a\",\"weight\":1},{\"value\":\"b\"}]");
    try T.expect("category", "values", "all values or to none");
    try r.set(c, "values", "[{\"value\":\"a\"},{\"value\":\"b\"}]");
    const s = try r.add(.subcategory, 0, 0);
    try T.expect("subcategory", "parent", "needed");
    try r.set(s, "parent", "\"category\"");
    try r.set(s, "values", "{\"a\":[1]}");
    try T.expect("subcategory", "values", "for \"b\"");
    try r.set(s, "values", "{\"a\":[1],\"b\":[2]}");
    const n = try r.add(.number, 0, 0);
    try T.expect("number", "", "not joined");
    try r.set(n, "low", "5");
    try T.expect("number", "high", "above the lower");
    const p = try r.add(.provider, 0, 0);
    const m = try r.add(.model, 0, 0);
    try T.expect("model", "provider", "needed");
    try T.expect("model", "model", "needed");
    try r.set(m, "provider", "\"provider\"");
    try r.set(m, "temperature", "3");
    try T.expect("model", "temperature", "0 to 2");
    const ai = try r.add(.ai_code, 0, 0);
    try r.setText(ai, "prompt", "Write {{ topic }}");
    try T.expect("code", "prompt", "no field \"topic\"");
    try r.setText(ai, "prompt", "Write {{ category ");
    try T.expect("code", "prompt", "expected");
    try r.setText(ai, "prompt", "Write");
    try T.expect("code", "prompt", "same prompt");
    try r.setText(ai, "prompt", "Write {{ model }}");
    try T.expect("code", "prompt", "no value");
    const k = try r.add(.check_python, 0, 0);
    try T.expect("check", "target", "needed");
    try r.set(k, "target", "\"code\"");
    try T.expect("check", "", "No Python here");
    try r.set(ai, "language", "\"rust\"");
    try T.expect("check", "target", "another language");
    const js = try r.add(.check_js, 0, 0);
    try T.expect(r.all()[js].name(), "target", "needed");
    try r.set(js, "target", "\"code\"");
    try T.expect(r.all()[js].name(), "target", "than JavaScript");
    try r.set(ai, "language", "\"typescript\"");
    try T.expect(r.all()[js].name(), "target", "TypeScript");
    try r.set(js, "mode", "\"lint\"");
    try T.expect(r.all()[js].name(), "mode", "style");
    try r.set(p, "type", "\"openai\"");
    try T.expect("provider", "address", "needed");
    try r.set(p, "address", "\"http://host.test/v1\"");
    try T.expect("provider", "address", "encryption");
    const f = try r.add(.formula, 0, 0);
    const g = try r.add(.formula, 0, 0);
    try r.setText(f, "text", "{{ formula_2 }}");
    try r.setText(g, "text", "{{ formula }}");
    try T.expect("formula", "", "circle");
    const src = try r.add(.source_file, 0, 0);
    try T.expect("source", "path", "needed");
    try r.set(src, "columns", "[\"category\"]");
    try T.expect("category", "", "Rename");
    const sh = try r.add(.shape, 0, 0);
    try r.setText(sh, "layout", "{\"a\":[\"{{ nope }}\"]}");
    try T.expect("result", "layout", "nope");
}

test "validate: a good recipe has no faults, and repositories are read" {
    const r = &T.r;
    r.init(T.mem.memory());
    const d = try r.add(.person, 0, 0);
    _ = d;
    const f = try r.add(.formula, 0, 0);
    try r.setText(f, "text", "{{ person.first_name }}");
    const got = try T.run(.{});
    try testing.expectEqual(@as(usize, 0), got.faults + got.warnings);
    try r.setText(f, "text", "{{ person.shoe }}");
    try T.expect("formula", "text", "shoe");
    try testing.expectEqualStrings("a/b", repository(" https://github.com/a/b/issues?x ").?);
    try testing.expectEqualStrings("a/b.c", repository("a/b.c.git").?);
    for ([_][]const u8{ "", "a", "/b", "a/", "a b/c", "a/.." }) |bad| try testing.expectEqual(null, repository(bad));
}
