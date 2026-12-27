const std = @import("std");
const js = @import("root.sig");
const Vm = js.Vm;

var vm: Vm = undefined;
fn poll(_: ?*anyopaque) bool {
    rounds += 1;
    return rounds > 20000;
}
var rounds: u32 = 0;

/// Runs a script; the answer is its last value, or the error, as text.
fn run(src: []const u8, buf: []u8, lang: js.Lang) []const u8 {
    rounds = 0;
    const v = go(src, lang) catch |e| {
        if (e == error.Stop) return vm.stop_reason;
        return vm.utf8(vm.exception, buf) catch "?";
    };
    vm.runJobs() catch |e| return if (e == error.Stop) vm.stop_reason else vm.utf8(vm.exception, buf) catch "?";
    if (v.as(.promise)) |p| return vm.utf8(p.d.promise.result, buf) catch "?";
    return vm.utf8(v, buf) catch "?";
}
fn go(src: []const u8, lang: js.Lang) js.Error!js.Value {
    const code = try vm.compileAs(src, "test", 1, .eval, lang);
    return js.run.callFunction(&vm, try vm.closure(code), js.Value.obj(vm.global), &.{}, js.Value.undef);
}
fn check(src: []const u8, want: []const u8) !void {
    return checkIn(.js, src, want);
}
fn checkIn(lang: js.Lang, src: []const u8, want: []const u8) !void {
    var buf: [8000]u8 = undefined;
    const got = run(src, &buf, lang);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("\n{s}\n  got  {s}\n  want {s}\n", .{ src, got, want });
        return error.Wrong;
    }
}
test "language" {
    try vm.init(.{ .memory = 64 << 20, .host = .{ .poll = poll } });
    defer vm.deinit();
    try cases(@embedFile("cases.txt"), .js);
    try cases(@embedFile("cases_ts.txt"), .ts);
}
fn cases(list: []const u8, lang: js.Lang) !void {
    // "source" lines, then "= answer"
    var from: usize = 0;
    var it = std.mem.splitScalar(u8, list, '\n');
    var at: usize = 0;
    var bad: usize = 0;
    var all: usize = 0;
    while (it.next()) |l0| {
        const l = std.mem.trimEnd(u8, l0, "\r");
        const next = at + l0.len + 1;
        if (std.mem.startsWith(u8, l, "= ")) {
            all += 1;
            checkIn(lang, list[from..at], l[2..]) catch {
                bad += 1;
            };
            from = next;
        }
        at = next;
    }
    if (bad > 0) std.debug.print("{d} of {d} wrong\n", .{ bad, all });
    try std.testing.expect(bad == 0);
}
test "memory is given back" {
    try vm.init(.{ .memory = 32 << 20, .host = .{ .poll = poll } });
    defer vm.deinit();
    try check(
        \\let s = 0; const keep = [];
        \\for (let i = 0; i < 300000; i++) { const o = { a: i, b: [i, i + 1], c: "x" + i }; s += o.b.length; if (i % 1000 == 0) keep.push(o); }
        \\keep.every((o, i) => o.a === i * 1000 && o.c === "x" + o.a && o.b[1] === o.a + 1) + " " + s
    , "true 600000");
    try check("const a = []; while (true) a.push(new Array(1000).fill(1));", "The page used up its memory");
}
test "scripts share their outermost variables" {
    try vm.init(.{ .memory = 64 << 20, .host = .{ .poll = poll } });
    defer vm.deinit();
    for ([_][]const u8{
        "let n = 0; const f = () => { n++; return () => n + k; }; var k = 10; function g() { return f()(); } class A { static x = n; y() { return A.x + n; } }",
        "for (let i = 0; i < 2; i++) { g(); setK = () => { k = i; }; } n += 100;",
        "try { let n = 1; (() => n)(); early; } catch (e) { var said = e.name; } let early = 1;",
    }) |s| _ = vm.evaluate(s, "test", 1, .script) catch return error.Wrong;
    try check("[n, k, f()(), new A().y(), said, typeof setK, globalThis.k, globalThis.n]+''", "102,10,113,103,ReferenceError,function,10,");
}
test "stopping" {
    try vm.init(.{ .memory = 32 << 20, .host = .{ .poll = poll } });
    defer vm.deinit();
    try check("try { while (true); } catch (e) { 1 } finally { 2 }", "The script ran too long and was stopped");
}
test "reading without running" {
    const S = struct {
        var r: js.Reader = undefined;
    };
    try S.r.init(256 << 20);
    defer S.r.deinit();
    const O = js.Reader.Options;
    // Where the mistake is, or nothing.
    for ([_]struct { O, []const u8, []const u8 }{
        .{ .{}, "import a from 'b';\nexport default await a;", "" },
        .{ .{}, "let a = 1;\n\nlet a = 2;", "3:5 Identifier 'a' has already been declared" },
        .{ .{}, "return 1", "1:1 Illegal return statement" },
        .{ .{ .kind = .function }, "await x; if (y) return 1;", "" },
        .{ .{ .kind = .function, .line = 10 }, "\nlet x = ;", "11:9 Unexpected token ';'" },
        .{ .{ .kind = .script }, "with (a) b; async function* f() { yield* g; }", "" },
        .{ .{}, "for (;;) {\n  /(/; }", "2:3 *" },
        .{ .{}, "x = {\n a: 1\n b: 2 }", "3:2 Unexpected identifier 'b'" },
        .{ .{}, "(" ** 5000, "1:* Too much nesting" },
        .{ .{ .lang = .jsx }, "const e = <A b={1}>{x} it's</A>;", "" },
        .{ .{ .lang = .jsx }, "const e = <A>\n</B>;", "2:* Expected corresponding JSX closing tag for <A>" },
        .{ .{}, "let a: number = 1;", "1:6 Unexpected token ':'" },
        .{ .{ .lang = .ts }, "import fs = require('fs'); @C class A { @I() b!: string; constructor(@J(X) private c: D<E>) {} @K m(): void {} }\nnamespace N { export const a = 1; } export = A;", "" },
        .{ .{ .lang = .ts }, "type A = {\n  a: string,\n  b: ;\n};", "3:6 Unexpected token ';'" },
        .{ .{ .lang = .ts }, "function f(a: number): Promise<void> {\n  let b: = a;\n}", "2:10 Unexpected token '='" },
        .{ .{ .lang = .tsx }, "import React, { useState, type FC } from 'react';\ninterface P { a?: string }\nexport const A: FC<P> = ({ a = '' }) => { const [b, c] = useState<string | null>(null); const r = useRef<HTMLDivElement>(null!); return <div ref={r} onClick={(e: React.MouseEvent<HTMLDivElement>) => c(a as string)}>{b?.length} it's <L<string> x='1' /></div>; };\nconst f = <T,>(x: T): x is T => true, g = <T extends object>(x: T) => <b>{x}</b>;\nexport default function <T>(p: T): void {}", "" },
    }) |c| {
        var b: [300]u8 = undefined;
        const got: []const u8 = if (S.r.check(c[1], c[0])) |m| try std.fmt.bufPrint(&b, "{d}:{d} {s}", .{ m.line, m.column, m.text() }) else "";
        if (!like(got, c[2])) {
            std.debug.print("\n{s}\n  got  {s}\n  want {s}\n", .{ c[1][0..@min(300, c[1].len)], got, c[2] });
            return error.Wrong;
        }
    }
    // Many in a row: the memory is given back.
    for (0..20000) |_| try std.testing.expect(S.r.check("const f = (a, b) => ({ a, b: [b, `${a} \u{e9}`] });", .{}) == null);
}
/// `*` stands for anything up to what follows it.
fn like(got: []const u8, want: []const u8) bool {
    const star = std.mem.indexOfScalar(u8, want, '*') orelse return std.mem.eql(u8, got, want);
    return std.mem.startsWith(u8, got, want[0..star]) and std.mem.endsWith(u8, got, want[star + 1 ..]);
}
