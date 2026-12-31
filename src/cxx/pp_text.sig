//! @zpm/cxx: what the preprocessor leaves, as text: definitions of macros (`-dM`, `-dD`, `-dN`) and
//! assembly, whose lines and spaces have to stay as they are.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const pp_ = @import("pp.sig");
const testkit = @import("testkit.sig");

const none = base.none;
const W = std.Io.Writer;
const Preprocessor = pp_.Preprocessor;

/// `#define NAME(parameters) text` as it stands in the source, without comments and its lines as one.
/// `name_only`: without what it stands for.
pub fn definition(p: *const Preprocessor, m: u32, name_only: bool, w: *W) W.Error!void {
    const x = p.macros.at(m);
    try w.print("#define {s}", .{p.symbols.text(x.name)});
    if (name_only) return w.writeByte('\n');
    // Behind the name.
    const f = p.fileAt(x.loc) orelse return w.writeByte('\n');
    var l: lex.Lexer = .init(f.src);
    l.i = x.loc - f.base;
    l.bol = false;
    l.directive = true;
    l.assembly = p.options.assembly;
    var in_params = x.func;
    var begins = true;
    while (true) {
        const t = l.next();
        if (t.kind == .newline or t.kind == .eof) break;
        if (!in_params) {
            if (begins or t.space) try w.writeByte(' ');
            begins = false;
        }
        try spell(f.src, t, w);
        if (in_params and t.kind == .r_paren) in_params = false;
    }
    if (begins) try w.writeByte(' ');
    try w.writeByte('\n');
}
/// The bytes of a token, without the ends of lines that a `\` took away.
fn spell(src: []const u8, t: lex.Raw, w: *W) W.Error!void {
    if (!t.spliced) return w.writeAll(src[t.start..t.end]);
    var i: usize = t.start;
    while (i < t.end) {
        const n = lex.spliceLen(src, @intCast(i));
        if (n != 0) {
            i += n;
            continue;
        }
        try w.writeByte(src[i]);
        i += 1;
    }
}

/// `-dM`: all that are defined at the end.
pub fn macros(p: *const Preprocessor, w: *W) W.Error!void {
    for (0..p.macros.len) |i| {
        const m: u32 = @intCast(i);
        const x = p.macros.at(m);
        if (x.special == .no and p.symbols.list.at(x.name).macro == m) try definition(p, m, false, w);
    }
}

/// Of `-dD` and `-dN`: the definitions in front of the token `at` of `out`, from the event `next` on.
/// True when there were some; each is a line, and the text goes on in a new one.
pub fn events(p: *const Preprocessor, next: *u32, at: u32, name_only: bool, w: *W) W.Error!bool {
    const before = next.*;
    while (next.* < p.events.len) : (next.* += 1) {
        const e = p.events.at(next.*);
        if (e.at > at) break;
        if (next.* == before) try w.writeByte('\n');
        if (e.macro != none) {
            try definition(p, e.macro, name_only, w);
        } else try w.print("#undef {s}\n", .{p.symbols.text(e.name)});
    }
    return next.* != before;
}

/// Assembly: a line for every line, and a space where one was.
pub fn assembly(p: *const Preprocessor, w: *W) W.Error!void {
    var file: ?*const pp_.File = null;
    var line: u32 = 1;
    for (p.out.slice(), 0..) |t, i| {
        if (t.kind == .eof) break;
        if (t.kind == .pragma) continue;
        // The end of the line before counts as space for macros, but not here.
        var space = t.flags.space;
        if (t.flags.bol and i != 0) {
            const f: ?*const pp_.File = p.fileAt(t.loc);
            const at = p.where(t.loc);
            const n = at.line;
            space = at.column > 1;
            // In one file messages of the assembler keep their lines, but for long holes.
            if (f == file and n > line and n - line < 100) {
                for (line..n) |_| try w.writeByte('\n');
            } else try w.writeByte('\n');
            file = f;
            line = n;
        } else if (i == 0) {
            file = p.fileAt(t.loc);
            line = p.where(t.loc).line;
        }
        if (space) try w.writeByte(' ');
        try w.writeAll(if (t.sym == none) t.kind.punct() else p.symbols.text(t.sym));
    }
    try w.writeByte('\n');
}

fn testText(comptime what: enum { macros, assembly, events }, source: []const u8, o: pp_.Options, w: *W) !void {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var b: testkit.Bench = undefined;
    try b.setup(&a, &.{ .{ "main.cc", source }, .{ "more.h", "#define MORE 7\nint gone;\n" } }, o);
    try b.p.run("main.cc");
    try std.testing.expectEqual(@as(u32, 0), b.log.errors);
    const p = &b.p;
    switch (what) {
        .macros => try macros(p, w),
        .assembly => try assembly(p, w),
        .events => {
            var next: u32 = 0;
            try std.testing.expect(try events(p, &next, p.out.len, true, w));
        },
    }
}

test "macros as text" {
    var buf: [1000]u8 = undefined;
    var w: W = .fixed(&buf);
    try testText(.macros,
        \\#define ONE 1
        \\#define ADD(a, b...) ((a) + /* no */ b) \
        \\   more
        \\#define GONE 2
        \\#undef GONE
        \\#define EMPTY
        \\int x = ONE;
    , .{ .predefined = "#__imacros \"more.h\"\n" }, &w);
    try std.testing.expectEqualStrings("#define MORE 7\n#define ONE 1\n#define ADD(a,b...) ((a) + b) more\n#define EMPTY \n", w.buffered());
    w = .fixed(&buf);
    try testText(.events, "#define A 1\n#undef A\nint x;", .{ .events = true }, &w);
    try std.testing.expectEqualStrings("\n#define A\n#undef A\n", w.buffered());
}

test "comments in front of directives and at the end" {
    var buf: [100]u8 = undefined;
    var w: W = .fixed(&buf);
    try testText(.assembly, "/* one */\n#define A 1 // two\nint a; // says\n", .{ .assembly = true, .comments = true, .features = .{ .c = true } }, &w);
    try std.testing.expectEqualStrings(" /* one */\n\nint a;\n // says\n", w.buffered());
}

test "assembly through the preprocessor" {
    var buf: [1000]u8 = undefined;
    var w: W = .fixed(&buf);
    try testText(.assembly,
        \\#define ENTRY(n) .globl n; n##_x:
        \\#define NOTHING_AT_ALL
        \\#define ONE 1
        \\#define SAVE(r) str r, [sp, #-16]!
        \\# it's a comment, #1
        \\ENTRY(start)
        \\    SAVE(x0)  // don't
        \\    mov x0, #':'
        \\#ifdef NOTHING
        \\    'x
        \\#endif
        \\1:  b 1b
        \\NOTHING_AT_ALL mov $ONE, %eax
        \\\name\()_end: .ascii "a//b"
    , .{ .assembly = true, .features = .{ .c = true } }, &w);
    try std.testing.expectEqualStrings(".globl start; start_x:\n str x0, [sp, #-16]!\n mov x0, #':'\n\n\n\n1: b 1b\n mov $1, %eax\n\\name\\()_end: .ascii \"a//b\"\n", w.buffered());
}
