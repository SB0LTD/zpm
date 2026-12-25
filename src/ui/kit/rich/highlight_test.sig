const std = @import("std");
const hl = @import("highlight.sig");
const t = std.testing;

var text_buf: [16384]u8 = undefined;

/// "kind:text" of every token, lines joined by " / ".
fn show(lang: hl.Lang, src: []const u8) ![]const u8 {
    var toks: [256]hl.Token = undefined;
    var state: hl.State = .{};
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (it.next()) |l| {
        const r = hl.line(lang, state, l, &toks);
        state = r.state;
        if (!first) n += (try std.fmt.bufPrint(text_buf[n..], " /", .{})).len;
        first = false;
        for (toks[0..r.count]) |k| n += (try std.fmt.bufPrint(text_buf[n..], " {s}:{s}", .{ short(k.kind), l[k.start..k.end] })).len;
    }
    return std.mem.trim(u8, text_buf[0..n], " ");
}

fn short(k: hl.Kind) []const u8 {
    return switch (k) {
        .plain => "?",
        .keyword => "kw",
        .type_name => "ty",
        .function => "fn",
        .string => "st",
        .escape => "esc",
        .number => "n",
        .constant => "k",
        .comment => "c",
        .operator => "o",
        .punctuation => "p",
        .preprocessor => "pp",
        .builtin => "b",
        .variable => "v",
        .property => "pr",
        .tag => "tag",
        .heading => "h",
        .inserted => "+",
        .deleted => "-",
    };
}

const Case = struct { hl.Lang, []const u8, []const u8 };
/// Each fragment on the right must appear in the token list.
const cases = [_]Case{
    .{ .zig, "const x: u7 = @import(\"a\\n\"); // hi", "kw:const p:: ty:u7 o:= b:@import p:( st:\"a esc:\\n st:\" p:); c:// hi" },
    .{ .zig, "    \\\\raw \" text\nfn go() void {}", "st:\\\\raw \" text / kw:fn fn:go p:() ty:void p:{}" },
    .{ .c, "#include <stdio.h>\nint main(void) { return 0x1F; } /* a\nb */ char c = '\\'';", "pp:#include st:<stdio.h> / ty:int fn:main p:( ty:void p:) p:{ kw:return n:0x1F p:; p:} c:/* a / c:b */ ty:char o:= st:' esc:\\' st:' p:;" },
    .{ .cpp, "auto s = R\"x(a)\" \n b)x\"; std::vector<int> v;", "kw:auto o:= st:R\"x(a)\"  / st: b)x\" p:; p::: ty:vector o:< ty:int o:> p:;" },
    .{ .csharp, "var s = @\"a\"\"b\nc\"; public async Task<int> Go() => 1;", "kw:var o:= st:@\"a\"\"b / st:c\" p:; kw:public kw:async ty:Task o:< ty:int o:> fn:Go p:() o:=> n:1 p:;" },
    .{ .java, "@Override public String x() { return null; }", "pp:@Override kw:public ty:String fn:x p:() p:{ kw:return k:null p:; p:}" },
    .{ .javascript, "const a = `x ${b + {c: 1}.c} y\nz` / 2; s.replace(/[/]a/g, '')", "kw:const o:= st:`x  p:${ o:+ p:{ p:: n:1 p:}. pr:c p:} st: y / st:z` o:/ n:2 p:; p:. fn:replace p:( st:/[/]a/g p:, st:'' p:)" },
    .{ .typescript, "export type A<T> = { readonly id: number };", "kw:export kw:type ty:A o:< ty:T o:> o:= p:{ kw:readonly p:: ty:number p:};" },
    .{ .jsx, "return <App name=\"x\" on={() => f(1)}>hi</App>;", "kw:return p:< tag:App pr:name p:= st:\"x\" pr:on p:={() o:=> fn:f p:( n:1 p:)}> p:</ tag:App p:>;" },
    .{ .python, "@dec\ndef f(self): return f\"a\" # c\n\"\"\"doc\nmore\"\"\" and True", "pp:@dec / kw:def fn:f p:( v:self p:): kw:return st:f\"a\" c:# c / st:\"\"\"doc / st:more\"\"\" kw:and k:True" },
    .{ .rust, "fn f<'a>(x: &'a str) -> Option<u8> { println!(r#\"a\"b\"#); 'c' } /* /* n */ */ 1", "kw:fn o:< v:'a o:> p:( p:: o:& v:'a ty:str p:) o:-> ty:Option o:< ty:u8 o:> p:{ b:println! p:( st:r#\"a\"b\"# p:); st:'c' p:} c:/* /* n */ */ n:1" },
    .{ .rust, "#[derive(Debug)]\nstruct A;", "pp:#[derive(Debug)] / kw:struct ty:A p:;" },
    .{ .go, "func main() { s := `a\nb`; fmt.Println(len(s), nil) }", "kw:func fn:main p:() p:{ p:: o:= st:`a / st:b` p:; p:. fn:Println p:( b:len p:( p:), k:nil p:) p:}" },
    .{ .swift, "@State var x: Int = 1; let s = #\"a\"b\"#", "pp:@State kw:var p:: ty:Int o:= n:1 p:; kw:let o:= st:#\"a\"b\"#" },
    .{ .kotlin, "fun f(a: Int) = \"x ${a} $a\"", "kw:fun fn:f p:( p:: ty:Int p:) o:= st:\"x  v:${a} st:  v:$a st:\"" },
    .{ .php, "<?php echo \"a $b\"; // c ?>\n<p>", "pp:<?php kw:echo st:\"a  v:$b st:\" p:; c:// c  pp:?> /" },
    .{ .php, "$x = new Foo(); # c", "v:$x o:= kw:new fn:Foo p:(); c:# c" },
    .{ .ruby, "def ok?(x) @a = :b end # c", "kw:def fn:ok? p:( p:) v:@a o:= p:: kw:end c:# c" },
    .{ .lua, "local s = [[a\nb]] --[[ c\nd ]] print(1) -- e", "kw:local o:= st:[[a / st:b]] c:--[[ c / c:d ]] b:print p:( n:1 p:) c:-- e" },
    .{ .sql, "SELECT count(*), 'it''s' FROM \"T\" WHERE a IS NOT NULL -- c", "kw:SELECT b:count p:( o:* p:), st:'it''s' kw:FROM pr:\"T\" kw:WHERE kw:IS kw:NOT k:NULL c:-- c" },
    .{ .json, "{\"a\": [1, -2.5e+3, true], \"b\": \"c\"}", "p:{ pr:\"a\" p:: p:[ n:1 p:, o:- n:2.5e+3 p:, k:true p:], pr:\"b\" p:: st:\"c\" p:}" },
    .{ .yaml, "a: 1 # c\nb: |\n  x: y\n\n  z\nc: [true, \"q\", w x]\n- d: &e 2", "pr:a p:: n:1 c:# c / pr:b p:: o:| / st:x: y / / st:z / pr:c p:: p:[ k:true p:, st:\"q\" p:, st:w st:x p:] / p:- pr:d p:: v:&e n:2" },
    .{ .toml, "[a.b]\nc = \"d\" # e\nf = '''x\ny'''", "p:[ pr:a p:. pr:b p:] / pr:c o:= st:\"d\" c:# e / pr:f o:= st:'''x / st:y'''" },
    .{ .ini, "; c\n[s]\nk = v\nn=3", "c:; c / h:[s] / pr:k  o:= st:v / pr:n o:= n:3" },
    .{ .html, "<!-- a\nb --><p class=\"x\">a &amp; b</p><script>let a = \"</p>\";</script><b>", "c:<!-- a / c:b --> p:< tag:p pr:class p:= st:\"x\" p:> esc:&amp; p:</ tag:p p:>< tag:script p:> kw:let o:= st:\"</p>\" p:;</ tag:script p:>< tag:b p:>" },
    .{ .html, "<style>\n.a { color: #fff; width: 10px }\n</style><i>", "p:< tag:style p:> / ty:.a p:{ pr:color p:: n:#fff p:; pr:width p:: n:10px p:} / p:</ tag:style p:>< tag:i p:>" },
    .{ .xml, "<?xml version='1.0'?><a:b c=\"d\n e\"/><![CDATA[ <x> ]]>", "p:<? tag:xml pr:version p:= st:'1.0' p:?>< tag:a:b pr:c p:= st:\"d / st: e\" p:/> st:<![CDATA[ <x> ]]>" },
    .{ .css, "@media (max-width: 1em) { a:hover, .b { margin: calc(1px + 2%); --x: red } } /* c", "kw:@media p:( pr:max-width p:: n:1em p:) p:{ pr:a p:: p:, ty:.b p:{ pr:margin p:: fn:calc p:( n:1px o:+ n:2% p:); v:--x p:: p:} p:} c:/* c" },
    .{ .markdown, "# T\n- **b** `c` [l](u)\n```js\nx\n```\nz", "h:# T / p:- kw:**b** st:`c` fn:[l] pr:(u) / p:```js / st:x / p:``` /" },
    .{ .shell, "$ sudo apt install x # c\nif [ \"$A\" = 1 ]; then echo $(ls -la); fi\nX=1 cat <<EOF | y\n$a\nEOF\ngit a \\\n  b", "p:$ b:sudo b:apt c:# c / kw:if o:[ st:\" v:$A st:\" o:= n:1 o:]; kw:then b:echo p:$( b:ls pr:-la o:); kw:fi / v:X o:= fn:1 o:<< kw:EOF o:| fn:y / st:$a / kw:EOF / b:git esc:\\ /" },
    .{ .powershell, "<# a\nb #> Get-ChildItem -Path $env:X | foreach { \"a $x\" } # c", "c:<# a / c:b #> fn:Get-ChildItem o:-Path v:$env:X o:| kw:foreach p:{ st:\"a  v:$x st:\" p:} c:# c" },
    .{ .batch, "@echo off\nREM hi\nset A=%B% & if exist x goto :end\n:end", "o:@ b:echo k:off / c:REM hi / kw:set o:= v:%B% o:& kw:if kw:exist kw:goto / h::end" },
    .{ .dockerfile, "FROM a:1 AS b\n# c\nRUN apt update && \\\n  ls -l\nCOPY x y", "kw:FROM kw:AS / c:# c / kw:RUN b:apt o:&& esc:\\ / b:ls pr:-l / kw:COPY" },
    .{ .diff, "--- a\n+++ b\n@@ -1 +1 @@\n-x\n+y\n z", "h:--- a / h:+++ b / pp:@@ -1 +1 @@ / -:-x / +:+y /" },
    .{ .makefile, "CC := gcc\nall: a.o # c\n\t@$(CC) -o x\nifeq ($(A),1)", "v:CC o::= / fn:all o:: c:# c / v:$(CC) pr:-o / kw:ifeq v:$(A)" },
    .{ .r, "f <- function(x) TRUE # c\ndata.frame(a = 1)", "o:<- kw:function p:( p:) k:TRUE c:# c / b:data.frame p:( o:= n:1 p:)" },
};

test "each language finds its tokens" {
    var bad: u32 = 0;
    for (cases) |c| {
        const got = try show(c[0], c[1]);
        if (!std.mem.eql(u8, got, std.mem.trim(u8, c[2], " "))) {
            bad += 1;
            std.debug.print("{s}\n  want {s}\n  got  {s}\n", .{ @tagName(c[0]), c[2], got });
        }
    }
    try t.expectEqual(0, bad);
}

test "names" {
    try t.expectEqual(hl.Lang.cpp, hl.detect("C++"));
    try t.expectEqual(hl.Lang.python, hl.detect("src/a.b/main.py"));
    try t.expectEqual(hl.Lang.typescript, hl.detect("ts:src/x.ts"));
    try t.expectEqual(hl.Lang.plain, hl.detect("mermaid"));
    try t.expectEqual(hl.Lang.plain, hl.detect(""));
    try t.expectEqualStrings("ps1", hl.Lang.powershell.extension());
    for (std.enums.values(hl.Lang)) |l| try t.expect(l == .plain or hl.detect(l.extension()) == l);
}

test "tokens are ordered and inside the line for any input" {
    var prng = std.Random.DefaultPrng.init(9);
    const r = prng.random();
    const pieces = "\"'`/*#<>{}()[]$@\\-=!?&%:;,._ \tabrRxe019\xc3\xa9~|+";
    var buf: [120]u8 = undefined;
    var toks: [200]hl.Token = undefined;
    var few: [3]hl.Token = undefined;
    for (std.enums.values(hl.Lang)) |l| {
        var state: hl.State = .{};
        for (0..4000) |_| {
            const n = r.uintLessThan(usize, buf.len);
            for (buf[0..n]) |*c| c.* = if (r.uintLessThan(u8, 40) == 0) r.int(u8) else pieces[r.uintLessThan(usize, pieces.len)];
            const res = hl.line(l, state, buf[0..n], &toks);
            try t.expect(!res.full);
            var at: u32 = 0;
            for (toks[0..res.count]) |k| {
                if (!(k.start >= at and k.end > k.start and k.end <= n)) {
                    std.debug.print("{s}: {any} after {d} of {f}\n", .{ @tagName(l), k, at, std.sig.fmtString(buf[0..n]) });
                    return error.BadToken;
                }
                at = k.end;
            }
            // A small array changes the tokens, never the state.
            const short_res = hl.line(l, state, buf[0..n], &few);
            try t.expect(short_res.state.eql(res.state));
            try t.expect(short_res.full or short_res.count == res.count);
            state = if (r.uintLessThan(u8, 20) == 0) .{} else res.state;
        }
    }
}

var big: [1 << 20]u8 = undefined;
const trace = false;
var many: [1 << 16]hl.Token = undefined;

fn now() i96 {
    return std.Io.Timestamp.now(t.io, .awake).nanoseconds;
}

test "one hostile line of 1 MiB takes linear time" {
    const units = [_][]const u8{ "a", "\"", "'", "`", "/*", "#", "<", "<a ", "{", "[", "[[", "$", "${", "%", "!", "\\", "&", "R\"", "=/[", "r#", "a ", "*a ", "<!--", "<?", "?>", "$(", "<<a ", "=", ":", "@", "0", "-", "\xff", "'a", "b\"" };
    var worst: f64 = 0;
    for (std.enums.values(hl.Lang)) |l| for (units) |u| {
        for (&big, 0..) |*c, i| c.* = u[i % u.len];
        if (trace) std.debug.print("{s} {f}\n", .{ @tagName(l), std.sig.fmtString(u) });
        const a = now();
        _ = hl.line(l, .{}, &big, &many);
        const ms = @as(f64, @floatFromInt(now() - a)) / 1e6;
        if (ms > 150) std.debug.print("slow: {s} {f} {d:.0} ms\n", .{ @tagName(l), std.sig.fmtString(u), ms });
        worst = @max(worst, ms);
    };
    std.debug.print("highlight: slowest 1 MiB line {d:.1} ms\n", .{worst});
    try t.expect(worst < @as(f64, if (@import("builtin").mode == .debug) 15_000 else 1500));
}

test "timing: 200 KB of code" {
    const unit = "pub fn parse(self: *Parser, text: []const u8) !u32 { // comment\n    const x = @min(text.len, 42); return error.Bad;\n}\n";
    const src = big[0 .. 200 * 1024];
    for (src, 0..) |*c, i| c.* = unit[i % unit.len];
    const a = now();
    var state: hl.State = .{};
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |l| {
        const r = hl.line(.zig, state, l, &many);
        state = r.state;
        n += r.count;
    }
    std.debug.print("200 KB of Zig: {d} tokens in {d:.2} ms\n", .{ n, @as(f64, @floatFromInt(now() - a)) / 1e6 });
}
