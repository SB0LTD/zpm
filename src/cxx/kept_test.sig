//! Tests of kept.sig and of what the preprocessor remembers for it.

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");
const unit = @import("unit.sig");
const kept = @import("kept.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const testkit = @import("testkit.sig");

const none = base.none;
const equal = std.testing.expectEqual;
const text = std.testing.expectEqualStrings;

const Program = struct {
    arena: base.Arena,
    bench: testkit.Bench,
    u: unit.Unit,

    fn read(x: *Program, src: []const u8) !void {
        x.arena = .{ .mem = &testkit.memory };
        const options: pp.Options = .{ .features = .{ .c = true, .standard = 17, .exceptions = false, .rtti = false, .keep = true } };
        try x.bench.setup(&x.arena, &.{.{ "main.c", src }}, options);
        try x.bench.p.run("main.c");
        try equal(0, x.bench.log.errors);
        x.u = try .init(&x.arena, &x.bench.symbols, &x.bench.log, .{}, options.features, x.bench.p.out.slice(), .small);
        x.u.lines = &x.bench.p;
        var p: parser.Parser = try .init(&x.arena, &x.u);
        try decls.translationUnit(&p);
        try equal(0, x.bench.log.errors);
    }
    fn named(x: *Program, name: []const u8) !u32 {
        const s = x.bench.symbols.find(name) orelse return error.TestUnexpectedResult;
        for (x.u.decls.slice(), 0..) |d, i| if (d.name == s and d.kind != .using_shadow) return @intCast(i);
        return error.TestUnexpectedResult;
    }
    /// A shape as text: `*size_t`, `[]T`, `(A,?)B`; `?` where there is none.
    fn shape(x: *Program, s: u32, w: *std.Io.Writer) !void {
        if (s == none) return w.writeByte('?');
        const y = x.u.kept.shapes.at(s).*;
        switch (y.kind) {
            .alias => return w.writeAll(x.u.text(x.u.decl(y.a).name)),
            .value_of => return w.writeAll("typeof"),
            .pointer => try w.writeByte('*'),
            .array => try w.writeAll("[]"),
            .atomic => try w.writeByte('@'),
            .function => {
                try w.writeByte('(');
                for (x.u.list(y.b), 0..) |k, i| {
                    if (i != 0) try w.writeByte(',');
                    try x.shape(x.u.kept.decls[k], w);
                }
                try w.writeByte(')');
            },
        }
        return x.shape(y.a, w);
    }
    fn expect(x: *Program, name: []const u8, want: []const u8) !void {
        var buf: [200]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try x.shape(x.u.kept.decls[try x.named(name)], &w);
        try text(want, w.buffered());
    }
};

test "the names of typedefs in types" {
    var x: Program = undefined;
    try x.read(
        \\typedef unsigned long size; typedef int num, *ptr;
        \\size a, *b, c[3], *d[2][4]; const num e; int plain, *q;
        \\size (*fp)(num, int, ptr *), *(*back(num first))[2];
        \\size f(const num *x, int n, num y[sizeof(ptr)]) { num z = (num)n; return z; }
        \\struct S { num m; int k; size bits : 3; ptr *p; } s;
        \\typedef struct S S; S *own; struct S *other;
        \\__typeof__(size) t1; __typeof__(a) t2; _Atomic(num) t3; _Atomic num t4;
    );
    try x.expect("a", "size");
    try x.expect("b", "*size");
    try x.expect("c", "[]size");
    try x.expect("d", "[][]*size");
    try x.expect("e", "num");
    try x.expect("plain", "?");
    try x.expect("q", "?");
    try x.expect("fp", "*(num,?,*ptr)size");
    try x.expect("back", "(num)*[]*size");
    try x.expect("f", "(*num,?,[]num)size");
    try x.expect("z", "num");
    try x.expect("m", "num");
    try x.expect("k", "?");
    try x.expect("bits", "size");
    try x.expect("p", "*ptr");
    try x.expect("own", "*S");
    try x.expect("other", "?");
    try x.expect("t1", "size");
    try x.expect("t2", "typeof");
    try x.expect("t3", "@num");
    try x.expect("t4", "@num");
}

test "declarations in their order" {
    var x: Program = undefined;
    try x.read(
        \\struct A; typedef struct B { struct C { int c; } in; } B;
        \\enum E { one, two }; int f(void); extern int v;
        \\int f(void) { typedef int local; struct L { local l; }; extern int far; _Static_assert(1, "yes"); return two; }
        \\int v = 4;
        \\_Static_assert(sizeof(B) == 4, "size"); __asm__("nop");
    );
    const Want = struct { kept.Item.Kind, []const u8, bool, bool };
    const wants = [_]Want{
        .{ .class, "A", false, true },      .{ .class, "C", true, true },       .{ .class, "B", true, true },
        .{ .alias, "B", false, true },      .{ .enumeration, "E", true, true }, .{ .function, "f", false, true },
        .{ .variable, "v", false, true },   .{ .alias, "local", false, false }, .{ .class, "L", true, false },
        .{ .variable, "far", false, false }, .{ .static_assert, "", false, false }, .{ .function, "f", true, true },
        .{ .variable, "v", true, true },    .{ .static_assert, "", false, true }, .{ .file_asm, "", false, true },
    };
    const items = x.u.kept.items.slice();
    try equal(wants.len, items.len);
    for (wants, items) |want, i| {
        try equal(want[0], i.kind);
        if (want[1].len != 0) try text(want[1], x.u.text(x.u.decl(i.a).name));
        try equal(want[2], i.defines);
        try equal(want[3], i.scope == unit.Unit.global);
    }
    try text("\"size\"", x.u.text(items[13].b));
}

test "expressions before they are settled" {
    var x: Program = undefined;
    try x.read(
        \\enum E { one, two }; typedef int num; struct S { int a, b[4]; };
        \\int f(int *p, int i) { return p[i] + two + sizeof(num) + __builtin_offsetof(struct S, b[2]) + __builtin_clz(4); }
    );
    var seen: [5]u32 = @splat(0);
    for (x.u.kept.originals) |o| {
        if (o == none) continue;
        const y = x.u.tree(o);
        switch (y.op) {
            .index => seen[0] += 1,
            .name => {
                try text("two", x.u.text(x.u.decl(y.a).name));
                seen[1] += 1;
            },
            .sizeof_type => {
                try std.testing.expect(x.u.kept.trees[o] == none);
                seen[2] += 1;
            },
            .offset_of => {
                const l = x.u.list(y.b);
                try equal(4, l.len);
                try text("b", x.u.text(x.u.decl(l[1]).name));
                try equal(1, l[2]);
                seen[3] += 1;
            },
            .call => {
                try text("__builtin_clz", x.u.text(x.u.tree(y.a).c));
                seen[4] += 1;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqualSlices(u32, &.{ 1, 1, 1, 1, 1 }, &seen);
}

test "macros with their parameters, and the literals that came from them" {
    var x: Program = undefined;
    try x.read(
        \\#define ONE 1
        \\#define TWO (ONE + 2)
        \\#define ADD(a, b) (a + b)
        \\#define SHOW(x) #x
        \\#define ALL(first, ...) first
        \\#define GONE 1
        \\#undef GONE
        \\int a = ONE; int b = TWO; int c = ADD(ONE, 5); const char *s = SHOW(q);
    );
    const p = &x.bench.p;
    const add = p.current(x.bench.symbols.find("ADD").?).?;
    try equal(2, p.paramNames(add).len);
    try text("b", x.u.text(p.paramNames(add)[1]));
    try equal(5, p.bodyOf(add).len);
    try text("__VA_ARGS__", x.u.text(p.paramNames(p.current(x.bench.symbols.find("ALL").?).?)[1]));
    try equal(null, p.current(x.bench.symbols.find("GONE").?));
    // Of every number and string in the source, the macro that it stood in.
    const wants = [_][2][]const u8{ .{ "1", "ONE" }, .{ "1", "ONE" }, .{ "2", "TWO" }, .{ "1", "ONE" }, .{ "5", "" }, .{ "\"q\"", "SHOW" } };
    var n: usize = 0;
    for (p.out.slice()) |t| {
        if (t.kind != .number and t.kind != .string_lit) continue;
        try text(wants[n][0], x.u.text(t.sym));
        if (p.placeAt(t.loc)) |k| {
            try text(wants[n][1], x.u.text(p.macros.at(k.macro).name));
            try text(wants[n][0], x.u.text(k.sym));
        } else try text(wants[n][1], "");
        try equal(8, p.where(t.loc).line);
        n += 1;
    }
    try equal(wants.len, n);
}
