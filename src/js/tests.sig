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
fn run(src: []const u8, buf: []u8) []const u8 {
    rounds = 0;
    const v = vm.evaluate(src, "test", 1, .eval) catch |e| {
        if (e == error.Stop) return vm.stop_reason;
        return vm.utf8(vm.exception, buf) catch "?";
    };
    vm.runJobs() catch |e| return if (e == error.Stop) vm.stop_reason else vm.utf8(vm.exception, buf) catch "?";
    if (v.as(.promise)) |p| return vm.utf8(p.d.promise.result, buf) catch "?";
    return vm.utf8(v, buf) catch "?";
}
fn check(src: []const u8, want: []const u8) !void {
    var buf: [8000]u8 = undefined;
    const got = run(src, &buf);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("\n{s}\n  got  {s}\n  want {s}\n", .{ src, got, want });
        return error.Wrong;
    }
}
test "language" {
    try vm.init(.{ .memory = 64 << 20, .host = .{ .poll = poll } });
    defer vm.deinit();
    const list = @embedFile("cases.txt");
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
            check(list[from..at], l[2..]) catch {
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
