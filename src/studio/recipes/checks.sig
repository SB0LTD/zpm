//! Looking at what models wrote: taking the code or the JSON out of an
//! answer, and checking JSON, Markdown, SQL and Python.
//!
//! Python is read by Python itself, only inside the studio's sandbox. SQL
//! gets a check of its form, not of its tables or of one product's full
//! grammar. JavaScript is read by the engine of the app's own web view, and
//! nothing of it runs. There is no reader of TypeScript yet, and the check
//! says so instead of letting everything pass.
const std = @import("std");
const json = @import("json_pull");
const js = @import("js");
const tools = @import("studio_tools");
const services = @import("studio_services");
const rows = @import("rows.sig");
const steps = @import("steps.sig");

pub const no_typescript = "TypeScript cannot be read here yet. Let the step write JavaScript.";
pub const no_style = "Only the grammar can be looked at yet, not the style.";

pub const Verdict = struct {
    ok: bool = true,
    buf: [160]u8 = undefined,
    len: u8 = 0,

    pub fn text(v: *const Verdict) []const u8 {
        return v.buf[0..v.len];
    }
    pub fn fail(comptime fmt: []const u8, args: anytype) Verdict {
        var v: Verdict = .{ .ok = false };
        var w: std.Io.Writer = .fixed(&v.buf);
        w.print(fmt, args) catch {};
        v.len = @intCast(rows.cut(w.buffered(), v.buf.len).len);
        return v;
    }
};

const blanks = " \t\r\n";

/// Without thoughts some models put before the answer.
pub fn spoken(answer: []const u8) []const u8 {
    const t = std.mem.trim(u8, answer, blanks);
    if (!std.mem.startsWith(u8, t, "<think>")) return t;
    const end = std.mem.find(u8, t, "</think>") orelse return "";
    return std.mem.trim(u8, t[end + 8 ..], blanks);
}

const Fence = struct { info: []const u8, body: []const u8, closed: bool, after: usize };

/// The next fenced block at or after `from`.
fn fence(s: []const u8, from: usize) ?Fence {
    var at = from;
    while (at < s.len) {
        const end = std.mem.findScalarPos(u8, s, at, '\n') orelse s.len;
        const line = std.mem.trimStart(u8, s[at..end], " ");
        const mark: u8 = if (line.len > 0) line[0] else 0;
        const n = run(line, mark);
        const next = @min(s.len, end + 1);
        if ((mark == '`' or mark == '~') and n >= 3 and end - at - line.len <= 3 and !(mark == '`' and std.mem.findScalar(u8, line[n..], '`') != null)) {
            const info = std.mem.trim(u8, line[n..], blanks);
            var a = next;
            while (a < s.len) {
                const e = std.mem.findScalarPos(u8, s, a, '\n') orelse s.len;
                const l = std.mem.trim(u8, s[a..e], blanks);
                if (l.len >= n and run(l, mark) == l.len) return .{ .info = info, .body = std.mem.trimEnd(u8, s[next..a], "\r\n"), .closed = true, .after = @min(s.len, e + 1) };
                a = e + 1;
            }
            return .{ .info = info, .body = std.mem.trimEnd(u8, s[next..], blanks), .closed = false, .after = s.len };
        }
        at = end + 1;
    }
    return null;
}
fn run(s: []const u8, c: u8) usize {
    var n: usize = 0;
    while (n < s.len and s[n] == c) n += 1;
    return n;
}

/// Only the code of an answer: the block in the right language, else the
/// first block, else all of it.
pub fn codeOf(answer: []const u8, language: []const u8) []const u8 {
    const t = spoken(answer);
    const base = language[0 .. std.mem.findScalar(u8, language, ':') orelse language.len];
    const short: []const u8 = if (std.mem.eql(u8, base, "python")) "py" else if (std.mem.eql(u8, base, "javascript")) "js" else if (std.mem.eql(u8, base, "typescript")) "ts" else if (std.mem.eql(u8, base, "rust")) "rs" else base;
    var first: ?[]const u8 = null;
    var at: usize = 0;
    while (fence(t, at)) |f| {
        const word = f.info[0 .. std.mem.findAny(u8, f.info, " {,") orelse f.info.len];
        if (std.ascii.eqlIgnoreCase(word, base) or std.ascii.eqlIgnoreCase(word, short)) return f.body;
        first = first orelse f.body;
        at = f.after;
    }
    return first orelse t;
}

/// The JSON value in an answer, null when there is none that is whole.
pub fn jsonOf(answer: []const u8) ?[]const u8 {
    const t = spoken(answer);
    if (rows.valid(t)) return t;
    var at: usize = 0;
    while (fence(t, at)) |f| {
        const b = std.mem.trim(u8, f.body, blanks);
        if (rows.valid(b)) return b;
        at = f.after;
    }
    // Words before and after: the first list or object that is whole.
    at = 0;
    var tries: usize = 0;
    while (std.mem.findAnyPos(u8, t, at, "{[")) |k| : (tries += 1) {
        if (tries > 50) return null;
        var depth: usize = 0;
        var text = false;
        var i = k;
        const end = while (i < t.len) : (i += 1) {
            const c = t[i];
            if (text) {
                if (c == '\\') i += 1 else if (c == '"') text = false;
            } else switch (c) {
                '"' => text = true,
                '{', '[' => depth += 1,
                '}', ']' => {
                    depth -= 1;
                    if (depth == 0) break i + 1;
                },
                else => {},
            }
        } else return null;
        if (rows.valid(t[k..end])) return t[k..end];
        at = k + 1;
    }
    return null;
}

/// Does a value have the form a JSON schema asks for? Types, members, lists,
/// choices, lengths and limits are looked at; `work` holds two copies.
pub fn fits(schema: []const u8, value: []const u8, work: []u8) Verdict {
    const half = work.len / 2;
    const s = tools.json.canonical(schema, work[0..half]) catch return .fail("The form of the answer is not valid or too long.", .{});
    const v = tools.json.canonical(value, work[half..]) catch return .fail("The answer is not valid JSON or too long.", .{});
    var b: [400]u8 = undefined;
    const why = tools.registry.mismatch(s, v, &b) orelse return .{};
    return .fail("{s}", .{why});
}

pub fn markdown(s: []const u8) Verdict {
    var at: usize = 0;
    while (fence(s, at)) |f| {
        if (!f.closed) return .fail("A code block is not closed.", .{});
        at = f.after;
    }
    // Tables: the row of dashes needs as many cells as the heads.
    var in_code: ?Fence = fence(s, 0);
    var before: []const u8 = "";
    at = 0;
    while (at < s.len) {
        if (in_code) |f| {
            const from = @intFromPtr(f.body.ptr) - @intFromPtr(s.ptr);
            if (at >= from or std.mem.findScalarPos(u8, s, at, '\n') == null or std.mem.findScalarPos(u8, s, at, '\n').? + 1 >= from) {
                at = f.after;
                before = "";
                in_code = fence(s, at);
                continue;
            }
        }
        const end = std.mem.findScalarPos(u8, s, at, '\n') orelse s.len;
        const line = std.mem.trim(u8, s[at..end], blanks);
        at = end + 1;
        if (isRule(line) and std.mem.findScalar(u8, before, '|') != null and cells(line) != cells(before)) return .fail("A table has {d} heads but {d} columns.", .{ cells(before), cells(line) });
        before = line;
    }
    return .{};
}
fn isRule(line: []const u8) bool {
    if (std.mem.findScalar(u8, line, '|') == null or std.mem.findScalar(u8, line, '-') == null) return false;
    return std.mem.findNone(u8, line, "|-: \t") == null;
}
fn cells(line: []const u8) usize {
    const t = std.mem.trim(u8, line, "| \t");
    var n: usize = 1;
    for (t, 0..) |c, i| n += @intFromBool(c == '|' and (i == 0 or t[i - 1] != '\\'));
    return n;
}

// ── SQL ─────────────────────────────────────────────────────────────────────

const Sql = struct {
    s: []const u8,
    at: usize = 0,
    dialect: []const u8,
    problem: ?[]const u8 = null,

    const Token = struct { kind: enum { end, word, quoted, text, number, sign }, text: []const u8 = "" };

    fn next(q: *Sql) Token {
        const s = q.s;
        while (q.at < s.len) {
            const c = s[q.at];
            if (std.mem.findScalar(u8, blanks, c) != null) {
                q.at += 1;
                continue;
            }
            const two = s[q.at..@min(s.len, q.at + 2)];
            if (std.mem.eql(u8, two, "--") or (c == '#' and std.mem.eql(u8, q.dialect, "mysql"))) {
                q.at = std.mem.findScalarPos(u8, s, q.at, '\n') orelse s.len;
                continue;
            }
            if (std.mem.eql(u8, two, "/*")) {
                const e = std.mem.findPos(u8, s, q.at + 2, "*/") orelse return q.stop("A remark is not closed.");
                q.at = e + 2;
                continue;
            }
            break;
        } else return .{ .kind = .end };
        const from = q.at;
        const c = s[from];
        const is = struct {
            fn f(d: []const u8, n: []const u8) bool {
                return std.mem.eql(u8, d, n);
            }
        }.f;
        if (c == '\'' or c == '"' or c == '`' or (c == '[' and (is(q.dialect, "tsql") or is(q.dialect, "sqlite")))) {
            const close: u8 = if (c == '[') ']' else c;
            q.at += 1;
            while (q.at < s.len) : (q.at += 1) {
                if (s[q.at] == '\\' and c != '[' and (is(q.dialect, "mysql") or is(q.dialect, "bigquery"))) {
                    q.at += 1;
                    continue;
                }
                if (s[q.at] != close) continue;
                if (q.at + 1 < s.len and s[q.at + 1] == close and c != '[') {
                    q.at += 1;
                    continue;
                }
                q.at += 1;
                const text = c == '\'' or (c == '"' and (is(q.dialect, "mysql") or is(q.dialect, "bigquery")));
                return .{ .kind = if (text) .text else .quoted, .text = s[from..q.at] };
            }
            return q.stop("A quote is not closed.");
        }
        if (c == '$' and is(q.dialect, "postgres")) {
            var e = from + 1;
            while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '_')) e += 1;
            if (e < s.len and s[e] == '$') {
                const mark = s[from .. e + 1];
                const z = std.mem.findPos(u8, s, e + 1, mark) orelse return q.stop("A quote is not closed.");
                q.at = z + mark.len;
                return .{ .kind = .text, .text = s[from..q.at] };
            }
        }
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '@' or c >= 0x80) {
            while (q.at < s.len and (std.ascii.isAlphanumeric(s[q.at]) or s[q.at] == '_' or s[q.at] == '@' or s[q.at] == '$' or s[q.at] >= 0x80)) q.at += 1;
            return .{ .kind = .word, .text = s[from..q.at] };
        }
        if (std.ascii.isDigit(c)) {
            while (q.at < s.len and (std.ascii.isAlphanumeric(s[q.at]) or s[q.at] == '.')) q.at += 1;
            return .{ .kind = .number, .text = s[from..q.at] };
        }
        q.at += 1;
        for ([_][]const u8{ "<=", ">=", "<>", "!=", "||", "::" }) |two| if (std.mem.startsWith(u8, s[from..], two)) {
            q.at = from + 2;
        };
        return .{ .kind = .sign, .text = s[from..q.at] };
    }
    fn stop(q: *Sql, why: []const u8) Token {
        q.problem = why;
        q.at = q.s.len;
        return .{ .kind = .end };
    }
};

/// Quotes, brackets, how statements begin and end, the order of a SELECT's
/// parts, and commas and operators with nothing beside them.
pub fn sql(s: []const u8, dialect: []const u8) Verdict {
    const starts = [_][]const u8{ "select", "with", "insert", "update", "delete", "create", "alter", "drop", "merge", "replace", "truncate", "explain", "begin", "commit", "rollback", "set", "pragma", "grant", "revoke", "declare", "use", "show", "describe", "values", "call", "exec", "execute", "analyze", "vacuum", "start", "if", "print", "end", "copy", "comment", "do", "refresh" };
    const clauses = [_][]const u8{ "select", "from", "where", "group", "having", "window", "order", "limit" };
    // Words that cannot follow a comma or an operator, nor end a statement.
    const parts = [_][]const u8{ "from", "where", "group", "having", "order", "limit", "union", "on", "join", "and", "or", "then", "end", "set", "values", "as" };
    const open_words = [_][]const u8{ "select", "from", "where", "by", "having", "limit", "join", "on", "and", "or", "in", "like", "between", "into", "table", "update", "then", "when", "union", "group", "order", "inner", "left", "right", "cross" };
    var q: Sql = .{ .s = s, .dialect = dialect };
    // For each open bracket: how far its SELECT has come.
    var stage: [64]u8 = @splat(0);
    var depth: usize = 0;
    var last: Sql.Token = .{ .kind = .end };
    var statements: usize = 0;
    var new = true;
    while (true) {
        const t = q.next();
        if (q.problem) |p| return .fail("{s}", .{p});
        const end = t.kind == .end or (t.kind == .sign and t.text[0] == ';');
        if (end and !new) {
            if (depth > 0) return .fail("A bracket is not closed.", .{});
            if (dangling(last) or (last.kind == .word and oneOf(last.text, &open_words))) return .fail("The statement ends after \"{s}\".", .{last.text});
        }
        if (t.kind == .end) break;
        if (end) {
            new = true;
            stage[0] = 0;
            last = .{ .kind = .end };
            continue;
        }
        if (new) {
            if (t.kind == .sign and t.text[0] == '(') {} else if (t.kind != .word or !oneOf(t.text, &starts)) return .fail("A statement cannot begin with \"{s}\".", .{rows.cut(t.text, 40)});
            statements += 1;
            new = false;
        }
        const member = last.kind == .sign and last.text[0] == '.';
        if (t.kind == .word and !member) {
            if (dangling(last) and oneOf(t.text, &parts)) return .fail("Something is missing between \"{s}\" and \"{s}\".", .{ last.text, t.text });
            if (last.kind == .word and oneOf(last.text, &.{ "select", "from", "where", "on", "by", "having" }) and oneOf(t.text, parts[0..9])) return .fail("Something is missing between \"{s}\" and \"{s}\".", .{ last.text, t.text });
            if (oneOf(t.text, &.{ "union", "intersect", "except" })) stage[depth] = 0;
            for (clauses, 1..) |c, k| if (std.ascii.eqlIgnoreCase(c, t.text)) {
                // DELETE FROM, UPDATE ... SET ... WHERE and the like have no SELECT.
                if (k == 1) {
                    stage[depth] = 1;
                } else if (stage[depth] > 0) {
                    const odd = (k == 2 and last.kind == .word and std.ascii.eqlIgnoreCase(last.text, "distinct")) or (k == 7 and stage[depth] >= 7);
                    if (k == 4 and last.kind == .word and std.ascii.eqlIgnoreCase(last.text, "within")) continue;
                    if (k <= stage[depth] and !odd) return .fail("{s} stands at the wrong place.", .{t.text});
                    stage[depth] = @intCast(k);
                }
            };
        } else if (t.kind == .sign) switch (t.text[0]) {
            '(', '[' => {
                depth += 1;
                if (depth == stage.len) return .fail("Brackets are nested too deep.", .{});
                stage[depth] = 0;
            },
            ')', ']' => {
                if (depth == 0) return .fail("A bracket is closed that was not opened.", .{});
                if (dangling(last)) return .fail("Something is missing before the bracket closes.", .{});
                depth -= 1;
            },
            ',' => if (dangling(last) or (last.kind == .sign and last.text[0] == '(') or (last.kind == .word and oneOf(last.text, &.{ "select", "from", "by" }))) return .fail("There is a comma with nothing before it.", .{}),
            else => {},
        };
        last = t;
    }
    if (statements == 0) return .fail("There is no statement.", .{});
    return .{};
}
fn dangling(t: Sql.Token) bool {
    if (t.kind != .sign) return false;
    for ([_][]const u8{ ",", "=", "<", ">", "<=", ">=", "<>", "!=", "||", "+", "-", "/", "." }) |x| if (std.mem.eql(u8, x, t.text)) return true;
    return false;
}
fn oneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |l| if (std.ascii.eqlIgnoreCase(l, word)) return true;
    return false;
}

// ── Python ──────────────────────────────────────────────────────────────────

/// Reads Python with Python's own grammar, in the sandbox. Nothing of the
/// checked code is run. One use at a time; the runner takes care of that.
pub const Python = struct {
    box: *tools.sandbox.Sandbox,
    workspace: *const tools.sandbox.Workspace,
    /// Holds a batch: at least twice the longest code.
    work: []u8,
    time_ms: u32 = 60_000,

    const script =
        \\import ast, json, warnings
        \\warnings.simplefilter('ignore')
        \\out = []
        \\for code in json.load(open('../in/recipe-codes.json', encoding='utf-8')):
        \\    try:
        \\        ast.parse(code)
        \\        out.append('')
        \\    except SyntaxError as e:
        \\        out.append('Line %s: %s' % (e.lineno, e.msg))
        \\    except Exception as e:
        \\        out.append('This cannot be read: ' + type(e).__name__)
        \\print(json.dumps(out))
    ;

    /// Null when Python checks work here; else why not.
    pub fn unavailable(p: *Python, out: []u8) ?[]const u8 {
        if (!p.box.status.proven()) return std.fmt.bufPrint(out, "Python checks need the sandbox. {s}", .{p.box.status.describe(out[out.len / 2 ..])}) catch "Python checks need the sandbox.";
        return switch (p.box.findPython(p.workspace)) {
            .ready => null,
            .not_installed => "Python checks need Python, which is not installed.",
            .not_readable => "Python is installed in a folder that the sandbox cannot read.",
        };
    }

    /// `codes`: JSON strings. False when the check itself failed; `note`
    /// then says why, and the verdicts mean nothing.
    pub fn check(p: *Python, codes: []const []const u8, out: []Verdict, cancel: ?*const services.net_socket.Cancel, note: *[]const u8) bool {
        var w = json.Writer.init(p.work);
        w.beginArray();
        for (codes) |c| w.raw(c);
        w.endArray();
        note.* = "The code is too long to check.";
        if (w.overflow) return false;
        note.* = "The sandbox could not run Python.";
        p.workspace.stage("recipe-codes.json", w.bytes()) catch return false;
        const r = p.box.run(p.workspace, .{ .language = .python, .code = script, .limits = .{ .time_ms = p.time_ms, .processes = 4 }, .cancel = cancel }) catch return false;
        if (r.end != .exited or r.code != 0) return false;
        const t = std.mem.trim(u8, r.output, blanks);
        if (!rows.valid(t)) return false;
        var it = (rows.Value{ .raw = t }).items();
        for (out[0..codes.len]) |*v| {
            const e = it.next() orelse return false;
            var b: [600]u8 = undefined;
            const s = json.unescape(e.escaped() orelse return false, &b) orelse "This is not valid Python.";
            v.* = if (s.len == 0) .{} else .fail("{s}", .{rows.cut(s, 150)});
        }
        return it.next() == null;
    }
};

// ── JavaScript ──────────────────────────────────────────────────────────────

/// Reads JavaScript, with JSX, and runs nothing of it. One use at a time:
/// `open`, any number of `check`, `close`.
pub const JavaScript = struct {
    var vm: js.Vm = undefined;

    pub fn open() bool {
        // (address space; memory is taken as it is needed)
        vm.init(.{ .memory = 256 << 20, .native_stack = 1 << 20 }) catch return false;
        return true;
    }
    pub fn close() void {
        vm.deinit();
    }

    /// `form`: "module", "snippet" or "auto". A snippet may also be what
    /// stands inside a function; `work` has room for a little more than it.
    pub fn check(code: []const u8, form: []const u8, work: []u8) Verdict {
        const s = std.mem.trim(u8, code, blanks);
        if (s.len == 0) return .fail("There is no code.", .{});
        if (deep(code)) return .fail("The brackets are nested too deep to be checked.", .{});
        vm.enter();
        const first = read(code, 1, .module) orelse return .{};
        if (std.mem.eql(u8, form, "module")) return first.verdict();
        const second = read(code, 1, .script) orelse return .{};
        const back = "Illegal return";
        if (std.mem.startsWith(u8, first.text(), back) or std.mem.startsWith(u8, second.text(), back)) {
            const inside = std.fmt.bufPrint(work, "async function piece() {{\n{s}\n}}", .{code}) catch return .fail("The code is too long to check.", .{});
            const third = read(inside, 0, .script) orelse return .{};
            return third.verdict();
        }
        // The reading that came further met the true mistake.
        return if (first.further(&second)) first.verdict() else second.verdict();
    }

    const Mistake = struct {
        buf: [120]u8 = undefined,
        len: usize = 0,
        line: u32 = 0,
        column: u32 = 0,

        fn text(m: *const Mistake) []const u8 {
            return m.buf[0..m.len];
        }
        fn further(m: *const Mistake, than: *const Mistake) bool {
            return m.line > than.line or (m.line == than.line and m.column > than.column);
        }
        fn verdict(m: *const Mistake) Verdict {
            return if (m.len == 0) .fail("The code is too long to check.", .{}) else .fail("Line {d}: {s}", .{ m.line, m.text() });
        }
    };
    /// Null: it can be read.
    fn read(code: []const u8, line: u32, kind: anytype) ?Mistake {
        // Nothing is collected while code is read, so do it between two.
        if (vm.heap.live > vm.heap.trigger) vm.collect();
        vm.syntax.len = 0;
        if (vm.compile(code, "code", line, kind, true)) |_| return null else |_| {}
        var m: Mistake = .{ .line = vm.syntax.line, .column = vm.syntax.column };
        const t = rows.cut(vm.syntax.message[0..vm.syntax.len], m.buf.len);
        @memcpy(m.buf[0..t.len], t);
        m.len = t.len;
        return m;
    }
    /// The parser goes into brackets with the thread's own stack.
    fn deep(code: []const u8) bool {
        var depth: usize = 0;
        for (code) |c| switch (c) {
            '(', '[', '{' => {
                depth += 1;
                if (depth > 200) return true;
            },
            ')', ']', '}' => depth -|= 1,
            else => {},
        };
        return false;
    }
};

const testing = std.testing;
test "checks: JavaScript" {
    try testing.expect(JavaScript.open());
    defer JavaScript.close();
    var work: [4096]u8 = undefined;
    for ([_][]const u8{
        "let x = 1;",
        "import a from \"b\"; export default a;",
        "const r = await fetch(\"/\");",
        "if (x) return 1;\nawait y;",
        "await y; return 1;",
        "var public = 1; with (a) b;",
        "const e = <b class=\"c\">{x}</b>;",
    }) |s| try testing.expectEqualStrings("", JavaScript.check(s, "auto", &work).text());
    try testing.expect(JavaScript.check("export const a = 1;", "module", &work).ok);
    try testing.expect(!JavaScript.check("return 1;", "module", &work).ok);
    const bad = JavaScript.check("let a = 1;\nlet x = ;", "auto", &work);
    try testing.expect(!bad.ok and std.mem.startsWith(u8, bad.text(), "Line 2: "));
    const inside = JavaScript.check("if (a) return 1;\nlet x = ;", "snippet", &work);
    try testing.expect(!inside.ok and std.mem.startsWith(u8, inside.text(), "Line 2: "));
    try testing.expect(!JavaScript.check(" \n", "auto", &work).ok);
    try testing.expect(!JavaScript.check("(" ** 5000, "auto", &work).ok);
    // Many in a row: the memory is given back.
    for (0..300) |_| try testing.expect(JavaScript.check("const f = (a, b) => ({ a, b: [b, `${a}`] });", "auto", &work).ok);
}
test "checks: code and JSON out of answers" {
    try testing.expectEqualStrings("print(1)", codeOf("Sure:\n```bash\npip\n```\n```python\nprint(1)\n```\nDone.", "python"));
    try testing.expectEqualStrings("select 1", codeOf("```\nselect 1\n```", "sql:sqlite"));
    try testing.expectEqualStrings("x = 1", codeOf("<think>``` hm</think>\nx = 1\n", "python"));
    try testing.expectEqualStrings("a\nb", codeOf("~~~py\r\na\nb\r\n", "python"));
    try testing.expectEqualStrings("{\"a\":[1]}", jsonOf("Here {it} is: {\"a\":[1]} ok").?);
    try testing.expectEqualStrings("[1]", jsonOf("```json\n[1]\n```").?);
    try testing.expectEqual(null, jsonOf("{\"a\": "));
    try testing.expectEqual(null, jsonOf("no"));
    var b: [4096]u8 = undefined;
    const schema = "{ \"type\":\"object\",\"properties\":{\"n\":{\"type\":\"integer\",\"enum\":[1,2]}},\"required\":[\"n\"],\"additionalProperties\":false}";
    try testing.expect(fits(schema, "{ \"n\" : 1 }", &b).ok);
    for ([_][]const u8{ "{}", "{\"n\":3}", "{\"n\":1,\"m\":1}", "[]" }) |bad| try testing.expect(!fits(schema, bad, &b).ok);
}

test "checks: Markdown" {
    for ([_][]const u8{ "# a\n\n```\n| a |\n|--|--|\n```\ntext", "| a | b |\n|---|:-:|\n| 1 | 2 |", "", "a --- b" }) |good| try testing.expect(markdown(good).ok);
    for ([_][]const u8{ "```\ncode", "x\n~~~\n```\n", "| a | b |\n|---|\n" }) |bad| try testing.expect(!markdown(bad).ok);
}

test "checks: SQL" {
    const good = [_][]const u8{
        "SELECT a, b.c FROM t b WHERE x = 'it''s' AND y IN (SELECT z FROM u ORDER BY z LIMIT 3) GROUP BY a HAVING count(*) > 1 ORDER BY a DESC LIMIT 5;",
        "with q as (select 1) select * from q union all select 2 from q order by 1",
        "INSERT INTO t (a, b) VALUES (1, 'x'), (2, '-- no');\n-- end\n",
        "DELETE FROM t WHERE a <> 1; UPDATE t SET a = a + 1 WHERE b IS NULL",
        "select [order], sum(x) over (partition by a order by b) from [my table] /* ; ( */",
        "SELECT EXTRACT(YEAR FROM d) FROM t WHERE d BETWEEN 1 AND 2",
        "CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT DEFAULT 'a')",
    };
    for (good) |s| {
        const v = sql(s, "sqlite");
        if (!v.ok) std.debug.print("{s}: {s}\n", .{ s, v.text() });
        try testing.expect(v.ok);
    }
    const bad = [_][]const u8{ "", "-- x", "Here is the query", "select a, from t", "select (1 from t", "select 1)", "select 'a from t", "select a from t where", "select a where x = 1 from t", "select a from t where x = and y", "select , a from t", "select a from t order by a where 1=1", "select f(a,) from t", "select from t" };
    for (bad) |s| {
        const v = sql(s, "sqlite");
        if (v.ok) std.debug.print("passed: {s}\n", .{s});
        try testing.expect(!v.ok and v.len > 5);
    }
    try testing.expect(sql("select $x$ ' $x$ from t", "postgres").ok and !sql("select $x$ ' $x$ from t", "ansi").ok);
}
