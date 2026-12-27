//! Runs tests of test262 (the tests of the language itself) on src/js, each
//! in an engine of its own. js_test262.py finds the tests, reads what stands
//! at their top, starts this and counts.
//!
//!     js_test262 SUITE LIST FROM
//!
//! LIST has a test a line, parted by tabs: file, how (sloppy, strict,
//! module), "async" or "", "raw" or "", files of the harness parted by
//! commas, phase and name of the error that must come. For each line from
//! FROM on it writes: number, "pass" or "fail", why.
const std = @import("std");
const js = @import("js");
const Value = js.Value;
const Object = js.Object;
const Error = js.Error;

var vm: js.Vm = undefined;
var io: std.Io = undefined;
var suite: []const u8 = "";
/// What stays, and what goes with each test.
var stays: js.heap.Arena = .{};
var mem: js.heap.Arena = .{};
var harness: js.heap.List([2][]const u8) = .{};
/// Files of the modules; the modules stand in an array of the engine.
var names: js.heap.List([]const u8) = .{};
const place = 20;
var until: f64 = 0;
var told: [2000]u8 = undefined;
var n_told: usize = 0;
const Phase = enum { harness, parse, resolution, runtime };
var phase: Phase = .harness;

fn now(_: ?*anyopaque) f64 {
    return @as(f64, @floatFromInt(std.Io.Clock.awake.now(io).nanoseconds)) / 1e6;
}
fn wall(_: ?*anyopaque) f64 {
    return @as(f64, @floatFromInt(std.Io.Clock.real.now(io).nanoseconds)) / 1e6;
}
fn poll(_: ?*anyopaque) bool {
    return now(null) > until;
}
fn say(comptime f: []const u8, a: anytype) void {
    var b: [3000]u8 = undefined;
    const s = std.fmt.bufPrint(&b, f, a) catch return;
    std.Io.File.stdout().writeStreamingAll(io, s) catch {};
}
fn read(a: *js.heap.Arena, path: []const u8) ![]const u8 {
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const b = try a.alloc(u8, @intCast(try f.length(io)));
    if (b.len > 0) _ = try f.readPositionalAll(io, b, 0);
    return b;
}

// What the tests may use of the host
fn arg(a: []const Value, i: usize) Value {
    return if (i < a.len) a[i] else Value.undef;
}
fn print(v: *js.Vm, _: Value, a: []const Value) Error!Value {
    const s = try v.utf8(arg(a, 0), told[n_told..]);
    n_told += s.len;
    return Value.undef;
}
fn evalScript(v: *js.Vm, _: Value, a: []const Value) Error!Value {
    // (stays until the test ends: the script may bring in modules)
    const c = (try v.text(arg(a, 0))).chars();
    const b = mem.alloc(u8, c.len() * 3) catch return v.outOfMemory();
    return v.evaluate(js.strings.toUtf8(c, b), "evalScript", 1, .script);
}
fn gc(v: *js.Vm, _: Value, _: []const Value) Error!Value {
    v.collect();
    return Value.undef;
}
fn detach(v: *js.Vm, _: Value, a: []const Value) Error!Value {
    _ = try v.invoke(arg(a, 0), "transfer", &.{});
    return Value.nil;
}
fn absent(v: *js.Vm, _: Value, _: []const Value) Error!Value {
    return v.throw(.TypeError, "The runner of the tests does not have this", .{});
}
fn host() Error!void {
    try vm.method(vm.global, "print", print, 1);
    const o = try vm.newObject();
    try vm.setName(vm.global, "$262", Value.obj(o));
    try vm.setName(o, "global", Value.obj(vm.global));
    try vm.method(o, "evalScript", evalScript, 1);
    try vm.method(o, "gc", gc, 0);
    // No second realm, no other threads
    try vm.method(o, "createRealm", absent, 0);
    try vm.method(o, "detachArrayBuffer", detach, 1);
    const g = try vm.newObject();
    try vm.setName(o, "agent", Value.obj(g));
    for ([_][]const u8{ "start", "broadcast", "getReport", "sleep", "monotonicNow" }) |n| try vm.method(g, n, absent, 0);
}

// Modules
/// The file that `name` means in the file `from`.
fn resolve(name: []const u8, from: []const u8) Error![]const u8 {
    if (!std.mem.startsWith(u8, name, "./") and !std.mem.startsWith(u8, name, "../")) return vm.throw(.TypeError, "No such module: {s}", .{name[0..@min(name.len, 200)]});
    var dir = from[0 .. std.mem.lastIndexOfScalar(u8, from, '/') orelse 0];
    var s = name;
    while (true) {
        if (std.mem.startsWith(u8, s, "./")) s = s[2..] else if (std.mem.startsWith(u8, s, "../")) {
            s = s[3..];
            dir = dir[0 .. std.mem.lastIndexOfScalar(u8, dir, '/') orelse 0];
        } else break;
    }
    const b = mem.alloc(u8, dir.len + 1 + s.len) catch return vm.outOfMemory();
    return std.fmt.bufPrint(b, "{s}/{s}", .{ dir, s }) catch unreachable;
}
fn add(path: []const u8, m: *Object) Error!u32 {
    if (vm.extra_roots[place].isUndef()) vm.extra_roots[place] = Value.obj(try vm.newArray(0));
    try js.object.append(&vm, vm.extra_roots[place].asObj(), Value.obj(m));
    return names.add(&mem, path) catch return vm.outOfMemory();
}
fn module(path: []const u8) Error!*Object {
    for (names.slice(), 0..) |n, i| if (std.mem.eql(u8, n, path)) return js.object.itemsOf(vm.extra_roots[place].asObj())[i].asObj();
    const src = read(&mem, path) catch return vm.throw(.TypeError, "No such module: {s}", .{path[path.len -| 200..]});
    const m = try js.module.compile(&vm, src, path, 1, .js);
    const i = try add(path, m);
    // (one that lacks a part is not found again)
    errdefer names.items[i] = "";
    try gather(m, path);
    return m;
}
fn gather(m: *Object, path: []const u8) Error!void {
    for (0..js.module.requests(m).len) |i| {
        var b: [600]u8 = undefined;
        const d = try module(try resolve(try vm.utf8(js.module.requests(m)[i], &b), path));
        try js.module.answer(&vm, m, d);
    }
}
fn import(v: *js.Vm, name: Value, from: ?*js.value.Source) Error!Value {
    const p = try js.promise.new(v);
    importTo(name, from, p) catch |e| {
        if (e == error.Stop) return e;
        try js.promise.reject(v, p, v.exception);
    };
    return Value.obj(p);
}
fn importTo(name: Value, from: ?*js.value.Source, p: *Object) Error!void {
    var b: [600]u8 = undefined;
    var fb: [1000]u8 = undefined;
    const base = if (from) |s| try vm.utf8(Value.str(s.name), &fb) else "";
    const m = try module(try resolve(try vm.utf8(name, &b), base));
    const done = try js.module.start(&vm, m);
    const f = try vm.native("", imported, 0);
    f.d.native.data = Value.obj(m);
    const both = try js.promise.functions(&vm, p);
    f.d.native.data2 = both[0];
    try js.promise.subscribe(&vm, done, Value.obj(f), both[1], Value.undef);
}
fn imported(v: *js.Vm, _: Value, _: []const Value) Error!Value {
    const d = &v.callee.d.native;
    const f = d.data2;
    return v.call(f, Value.undef, &.{try js.module.namespace(v, d.data.asObj())});
}

const Test = struct { path: []const u8, how: []const u8, later: bool, raw: bool, includes: []const u8, phase: []const u8, name: []const u8 };

fn include(name: []const u8) Error!void {
    const src = for (harness.slice()) |h| {
        if (std.mem.eql(u8, h[0], name)) break h[1];
    } else blk: {
        const path = stays.alloc(u8, suite.len + name.len + 9) catch return vm.outOfMemory();
        _ = std.fmt.bufPrint(path, "{s}/harness/{s}", .{ suite, name }) catch unreachable;
        const s = read(&stays, path) catch return vm.throw(.TypeError, "The suite has no harness/{s}", .{name});
        _ = harness.add(&stays, .{ path[suite.len + 9 ..], s }) catch return vm.outOfMemory();
        break :blk s;
    };
    _ = try vm.evaluate(src, name, 1, .script);
}
fn go(t: Test, src: []const u8) Error!void {
    phase = .harness;
    try host();
    if (!t.raw) {
        try include("assert.js");
        try include("sta.js");
        if (t.later) try include("doneprintHandle.js");
        var it = std.mem.tokenizeScalar(u8, t.includes, ',');
        while (it.next()) |n| try include(n);
    }
    phase = .parse;
    if (std.mem.eql(u8, t.how, "module")) {
        const m = try js.module.compile(&vm, src, t.path, 1, .js);
        phase = .resolution;
        _ = try add(t.path, m);
        try gather(m, t.path);
        const p = try js.module.start(&vm, m);
        phase = .runtime;
        try vm.runJobs();
        switch (p.d.promise.state) {
            0 => return vm.throw(.Error, "The module never came to its end", .{}),
            2 => return vm.throwValue(p.d.promise.result),
            else => return,
        }
    }
    const code = try vm.compile(src, t.path, 1, .script, false);
    phase = .runtime;
    _ = try vm.call(Value.obj(try vm.closure(code)), Value.obj(vm.global), &.{});
    try vm.runJobs();
}
/// Why it failed; empty: it passed.
fn verdict(t: Test, out: []u8) []const u8 {
    mem.reset();
    names = .{};
    n_told = 0;
    const strict = std.mem.eql(u8, t.how, "strict");
    const file = read(&mem, t.path) catch return "can't read the file";
    const src = if (strict) std.fmt.bufPrint(mem.alloc(u8, file.len + 14) catch return "no memory", "\"use strict\";\n{s}", .{file}) catch unreachable else file;
    until = now(null) + 10000;
    vm.init(.{ .host = .{ .poll = poll, .now = wall, .import = import } }) catch return "the engine does not start";
    defer vm.deinit();
    const wants = t.name.len > 0;
    go(t, src) catch |e| {
        if (e == error.Stop) return std.fmt.bufPrint(out, "{s}", .{vm.stop_reason}) catch "stopped";
        const x = vm.exception;
        var nb: [100]u8 = undefined;
        const name = nameOf(x, &nb) catch "?";
        if (wants and std.mem.eql(u8, name, t.name) and std.mem.eql(u8, @tagName(phase), t.phase)) return "";
        var tb: [400]u8 = undefined;
        const words = vm.utf8(x, &tb) catch "?";
        return std.fmt.bufPrint(out, "{s}{s}{s}: {s} [{s}]", .{ @tagName(phase), if (wants) ", instead of " else "", t.name, words, name }) catch "an error";
    };
    if (wants) return std.fmt.bufPrint(out, "no {s} came ({s})", .{ t.name, t.phase }) catch "no error came";
    if (!t.later) return "";
    const s = told[0..n_told];
    if (std.mem.indexOf(u8, s, "Test262:AsyncTestFailure") != null) return std.fmt.bufPrint(out, "{s}", .{s[0..@min(s.len, 400)]}) catch "async failure";
    return if (std.mem.indexOf(u8, s, "Test262:AsyncTestComplete") != null) "" else "it never said that it was done";
}
fn nameOf(x: Value, out: []u8) Error![]const u8 {
    if (!x.isObject()) return "a value";
    return vm.utf8(try vm.getName(try vm.getName(x, "constructor"), "name"), out);
}

pub fn main(init: std.process.Init) !void {
    io = init.io;
    const argv = try init.minimal.args.toSlice(std.heap.page_allocator);
    if (argv.len < 4) return say("js_test262 SUITE LIST FROM\n", .{});
    stays.region = try js.heap.Region.reserve(256 << 20);
    mem.region = try js.heap.Region.reserve(256 << 20);
    suite = argv[1];
    const from = try std.fmt.parseInt(usize, argv[3], 10);
    var lines = std.mem.splitScalar(u8, try read(&stays, argv[2]), '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        if (n < from or l.len == 0) continue;
        var f: [7][]const u8 = @splat("");
        var it = std.mem.splitScalar(u8, l, '\t');
        for (&f) |*x| x.* = it.next() orelse "";
        var b: [2000]u8 = undefined;
        const why = verdict(.{ .path = f[0], .how = f[1], .later = f[2].len > 0, .raw = f[3].len > 0, .includes = f[4], .phase = f[5], .name = f[6] }, &b);
        var clean: [2000]u8 = undefined;
        for (clean[0..why.len], why) |*to, c| to.* = if (c < ' ') ' ' else c;
        say("{d}\t{s}\t{s}\n", .{ n, if (why.len == 0) "pass" else "fail", clean[0..why.len] });
    }
}
