const std = @import("std");
const d = @import("diagram.sig");
const sc = d.scene;
const t = std.testing;

var work: d.Work = undefined;
var room: sc.Room(6000, 40000, 64 * 1024) = undefined;
var scene: d.Scene = undefined;
var fault: d.Fault = .{};
var out: [1 << 20]u8 = undefined;

fn show(src: []const u8) !void {
    scene = .init(room.storage());
    d.draw(&work, src, sc.plain, &scene, &fault) catch |e| {
        std.debug.print("line {d}: {s}\n{s}\n", .{ fault.line, fault.what, src });
        return e;
    };
    try t.expect(scene.n > 0 and scene.w > 0 and scene.h > 0 and scene.w < 40000 and scene.h < 40000);
    for (scene.shapes()) |s| {
        const b = scene.bounds(s, sc.plain);
        for (b) |x| try t.expect(std.math.isFinite(x));
        try t.expect(b[0] > -1 and b[1] > -1 and b[2] < scene.w + 1 and b[3] < scene.h + 1);
    }
}
fn has(text: []const u8) bool {
    for (scene.shapes()) |s| if (s.kind == .text and std.mem.eql(u8, scene.textOf(s), text)) return true;
    return false;
}
fn count(kind: sc.Shape.Kind) usize {
    var n: usize = 0;
    for (scene.shapes()) |s| n += @intFromBool(s.kind == kind);
    return n;
}
fn refused(src: []const u8, line: u32, part: []const u8) !void {
    scene = .init(room.storage());
    try t.expectError(error.Bad, d.draw(&work, src, sc.plain, &scene, &fault));
    if (fault.line != line or std.mem.find(u8, fault.what, part) == null) {
        std.debug.print("line {d}: {s}\n", .{ fault.line, fault.what });
        return error.WrongFault;
    }
    try t.expectEqual(@as(usize, 0), scene.n);
}

pub const samples = [_][]const u8{
    \\flowchart TD
    \\  A[Start] --> B{Is it?}
    \\  B -->|Yes| C([OK])
    \\  B -- No --> D[(Store)]
    \\  C --> E((End)) & F>flag]
    \\  D -.-> G[[Sub]] ==> H{{Hex}}
    \\  H --x I[/In/] --o J[\Out\] <--> K[/Trap\] ~~~ L[\Down/]
    \\  L --> A
    \\  E --> E
    \\  classDef hot fill:#f96,stroke:#333,stroke-width:2px;
    \\  class C,D hot
    \\  style A fill:navy,color:#fff
    \\  linkStyle 0 stroke:red
    ,
    \\---
    \\title: x
    \\---
    \\%%{init: {'theme':'dark'}}%%
    \\graph LR
    \\  subgraph one [The "first"]
    \\    direction TB
    \\    a1-->a2
    \\    subgraph deep
    \\      a3 --> a4
    \\    end
    \\  end
    \\  subgraph two
    \\    b1:::x --> b2@{ shape: docs, label: "Many" }
    \\  end
    \\  one --> two
    \\  c1 --> one; two ---> c2
    \\  a2 e1@--> a3
    \\  e1@{ animate: true }
    ,
    \\sequenceDiagram
    \\  autonumber
    \\  title: Talk
    \\  box lightblue Group
    \\  participant A as Alice
    \\  actor B as Bob
    \\  end
    \\  A->>+B: Hello<br/>there
    \\  B-->>-A: Hi
    \\  Note right of B: thinks
    \\  Note over A,B: both
    \\  loop every day
    \\    A-)C: async
    \\    alt good
    \\      C--xA: lost
    \\    else bad
    \\      A->>A: self
    \\    end
    \\  end
    \\  create participant D
    \\  A->>D: new
    \\  destroy D
    \\  D-->>A: bye
    \\  rect rgb(200, 220, 240)
    \\    A->B: line
    \\  end
    ,
    \\classDiagram
    \\  Animal <|-- Duck
    \\  Animal : +int age
    \\  Animal: +isMammal() bool
    \\  class Duck{
    \\    <<interface>>
    \\    +String beakColor
    \\    -List~int~ sizes
    \\    +swim()
    \\  }
    \\  Duck "1" *-- "many" Leg : has
    \\  Animal ..> Food
    \\  note for Duck "can fly"
    \\  namespace Things {
    \\    class Food
    \\    class Leg
    \\  }
    ,
    \\stateDiagram-v2
    \\  direction LR
    \\  [*] --> Still
    \\  Still --> [*]
    \\  Still --> Moving : go
    \\  Moving --> Still
    \\  Moving : it moves
    \\  state "Long name" as L
    \\  state Work {
    \\    [*] --> one
    \\    one --> two
    \\    --
    \\    [*] --> three
    \\  }
    \\  Moving --> Work
    \\  state c <<choice>>
    \\  Work --> c
    \\  c --> L : x > 1
    \\  note right of L
    \\    several
    \\    lines
    \\  end note
    ,
    \\pie showData
    \\  title Pets
    \\  "Dogs" : 386
    \\  "Cats" : 85.5
    \\  "Rats" : 0
    ,
    \\gantt
    \\  title A plan
    \\  dateFormat YYYY-MM-DD
    \\  excludes weekends
    \\  section One
    \\  First :done, a1, 2024-01-01, 10d
    \\  Second :active, after a1, 5d
    \\  section Two
    \\  Third :crit, b1, 2024-01-10, 2024-01-20
    \\  Mark :milestone, after b1, 0d
    ,
};

test "every kind is drawn" {
    for (samples) |s| {
        try show(s);
        const svg = sc.toSvg(&scene, &sc.light, &out) orelse return error.TooLong;
        try t.expect(std.mem.endsWith(u8, svg, "</svg>\n"));
    }
    try show(samples[0]);
    for ([_][]const u8{ "Start", "Is it?", "Yes", "No", "End", "flag" }) |w| try t.expect(has(w));
    try show(samples[2]);
    for ([_][]const u8{ "Alice", "Hello", "there", "loop", "every day", "good", "bad", "Talk" }) |w| try t.expect(has(w));
    try show(samples[3]);
    for ([_][]const u8{ "+int age", "+isMammal() : bool", "-List<int> sizes", "«interface»", "many" }) |w| try t.expect(has(w));
    try show(samples[5]);
    for ([_][]const u8{ "Pets", "82%", "Dogs", "[85.5]" }) |w| try t.expect(has(w));
}

test "arrows of every kind" {
    try show("graph LR\nA-->B---C-.->D-.-E==>F===G--xH--oI<-->J x--x K o--o L ~~~ M");
    try show("flowchart TD; A-- some text -->B; B-. dots .->C; C== thick ==>D; D-->|\"a | b\"|E");
    try t.expect(has("some text") and has("dots") and has("thick"));
    try show("graph TD\n  A --> B\n  A --> B\n  B --> A\n  A --> A\n  A --> A");
    try show("graph TD\nmy-node.x --> Größe\nשלום --> 日本");
    try t.expect(has("my-node.x") and has("שלום"));
}

test "every shape by name" {
    const names = "rect rounded stadium fr-rect cyl circle odd diam hex lean-r lean-l trap-b trap-t dbl-circ text notch-rect lin-rect sm-circ fr-circ fork hourglass brace brace-r braces bolt doc docs delay h-cyl lin-cyl curv-trap div-rect tri flip-tri win-pane f-circ lin-doc tag-doc notch-pent sl-rect st-rect flag bow-rect cross-circ tag-rect";
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, names, ' ');
    var i: usize = 0;
    n += (try std.fmt.bufPrint(buf[n..], "flowchart LR\n", .{})).len;
    while (it.next()) |w| : (i += 1) n += (try std.fmt.bufPrint(buf[n..], "n{d}@{{ shape: {s}, label: \"{s}\" }} --> n{d}\n", .{ i, w, w, i + 1 })).len;
    try show(buf[0..n]);
}

test "what is wrong is said with its line" {
    try refused("", 1, "empty");
    try refused("hello world", 1, "no kind");
    try refused("erDiagram\n A ||--o{ B : x", 1, "not drawn yet");
    try refused("graph TD\nA[open --> B", 2, "not closed");
    try refused("graph TD\nA --> \n", 3, "name was expected");
    try refused("graph XX\nA", 1, "direction");
    try refused("graph TD\nsubgraph a\nb", 3, "no \"end\"");
    try refused("graph TD\nA\nend", 3, "without");
    try refused("graph TD\nA -- text B", 2, "not finished");
    try refused("sequenceDiagram\nA->>B: x\nloop a\n", 4, "no \"end\"");
    try refused("sequenceDiagram\nA says B", 2, "not a message");
    try refused("pie\n\"a\" : -1", 2, "0 or more");
    try refused("gantt\nTask : 3d", 2, "beginning");
    try refused("stateDiagram-v2\nstate a {\nb", 3, "closing bracket");
    try refused("classDiagram\nclass A {\nx", 2, "closing bracket");
}

test "long and odd diagrams end" {
    const big = struct {
        var buf: [d.max_source + 10]u8 = undefined;
    };
    for ([_][]const u8{ "A --> B\n", "A[x]-->B{y}-->C\n", "subgraph x\n", "a & b & c & d --> e & f & g & h\n", "A" }, 0..) |line, k| {
        var n: usize = 0;
        n += (try std.fmt.bufPrint(&big.buf, "graph TD\n", .{})).len;
        while (n + line.len < d.max_source) : (n += line.len) @memcpy(big.buf[n..][0..line.len], line);
        scene = .init(room.storage());
        d.draw(&work, big.buf[0..n], sc.plain, &scene, &fault) catch |e| try t.expect(e == error.TooLarge or e == error.Bad);
        _ = k;
    }
    // Many nodes in a row, and many beside each other.
    for ([_]bool{ true, false }) |row| {
        var n: usize = (try std.fmt.bufPrint(&big.buf, "graph LR\n", .{})).len;
        for (0..150) |i| n += (try std.fmt.bufPrint(big.buf[n..], "n{d} --> n{d}\n", .{ if (row) i else 0, i + 1 })).len;
        try show(big.buf[0..n]);
    }
}

test "cut and damaged diagrams neither crash nor hang" {
    for (samples) |s| for (0..s.len) |n| {
        scene = .init(room.storage());
        d.draw(&work, s[0..n], sc.plain, &scene, &fault) catch |e| {
            try t.expect((e == error.Bad and fault.what.len > 0) or e == error.TooLarge);
        };
    };
    var rng = std.Random.DefaultPrng.init(5);
    const r = rng.random();
    var buf: [2048]u8 = undefined;
    var drawn: usize = 0;
    for (0..12000) |_| {
        const s = samples[r.uintLessThan(usize, samples.len)];
        @memcpy(buf[0..s.len], s);
        var n = s.len;
        for (0..1 + r.uintLessThan(usize, 5)) |_| {
            const at = r.uintLessThan(usize, n);
            switch (r.uintLessThan(u8, 5)) {
                0 => buf[at] = r.intRangeAtMost(u8, 9, 126),
                1 => buf[at] = "[](){}<>-=.|&;:\"%\n~+*"[r.uintLessThan(usize, 21)],
                2 => {
                    const l = @min(n - at, r.uintLessThan(usize, 30));
                    std.mem.copyForwards(u8, buf[at .. n - l], buf[at + l .. n]);
                    n -= l;
                    if (n < 20) break;
                },
                3 => {
                    const l = @min(n - at, 20);
                    if (n + l < buf.len) {
                        std.mem.copyBackwards(u8, buf[at + l .. n + l], buf[at..n]);
                        n += l;
                    }
                },
                else => buf[at] = r.int(u8),
            }
        }
        scene = .init(room.storage());
        d.draw(&work, buf[0..n], sc.plain, &scene, &fault) catch continue;
        drawn += 1;
        for (scene.shapes()) |x| for (scene.bounds(x, sc.plain)) |v| try t.expect(std.math.isFinite(v));
    }
    try t.expect(drawn > 500);
}
