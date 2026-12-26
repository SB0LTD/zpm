//! Diagrams from text: flowcharts, sequence, class and state diagrams, pie
//! and Gantt charts, in the text form that Mermaid's documentation
//! describes; and pictures from SVG. Parser, layout and drawing are our own.
//! Nothing here loads anything, runs anything or allocates: the caller gives
//! the room, and what does not fit in it is an error with its reason.
const std = @import("std");
pub const scene = @import("scene.sig");
pub const layered = @import("layered.sig");
pub const graph = @import("graph.sig");
pub const color = @import("color.sig");
pub const svg = @import("svg.sig");
const rd = @import("reader.sig");
const flow = @import("flow.sig");
const uml = @import("uml.sig");
const sequence = @import("sequence.sig");
const charts = @import("charts.sig");

pub const Scene = scene.Scene;
pub const Measure = scene.Measure;
pub const Fault = rd.Fault;
pub const Error = rd.Error;
/// Longer texts are refused.
pub const max_source = 64 * 1024;

/// One for all diagrams of a thread.
pub const Work = struct {
    graph: graph.Graph,
    uml: uml.Work,
    sequence: sequence.Work,
    charts: charts.Work,
};

pub const Kind = enum { flow, sequence, class, state, pie, gantt };

/// Reads `source` and draws it into `out`, which is emptied first. On
/// `error.Bad` the fault says what is wrong on which line.
pub fn draw(k: *Work, source: []const u8, m: Measure, out: *Scene, fault: *Fault) Error!void {
    out.* = .init(out.s);
    fault.* = .{};
    build(k, source, m, out, fault) catch |e| {
        out.* = .init(out.s);
        if (e == error.TooLarge) fault.* = .{ .what = "the diagram is too large to draw" };
        return e;
    };
}

fn build(k: *Work, source: []const u8, m: Measure, out: *Scene, fault: *Fault) Error!void {
    var r: rd.Reader = .{ .src = source, .fault = fault };
    if (source.len > max_source) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(source)) return r.bad("the text is not valid");
    // Settings before the diagram do not change how it looks here.
    r.blank();
    if (r.starts("---")) {
        r.skipLine();
        while (r.nextLine()) |l| {
            if (std.mem.eql(u8, l, "---")) break;
        } else return r.bad("the settings before the diagram are not closed");
        r.blank();
    }
    const at = r.at;
    k.graph.reset(m);
    if (r.word("flowchart") or r.word("graph") or r.word("flowchart-elk")) {
        try flow.read(r, &k.graph, &k.uml.flow);
        if (k.graph.n_nodes == 0) return r.bad("the diagram has no nodes");
        return k.graph.draw(out);
    }
    if (r.word("sequenceDiagram")) return sequence.draw(r, &k.sequence, m, out);
    if (r.word("classDiagram") or r.word("classDiagram-v2")) {
        try uml.classes(r, &k.graph, &k.uml);
        return k.graph.draw(out);
    }
    if (r.word("stateDiagram") or r.word("stateDiagram-v2")) {
        try uml.states(r, &k.graph, &k.uml);
        return k.graph.draw(out);
    }
    if (r.word("pie")) return charts.pie(r, &k.charts, m, out);
    if (r.word("gantt")) return charts.gantt(r, &k.charts, m, out);
    if (r.end()) return r.badAt(at, "the diagram is empty");
    for ([_][]const u8{ "erDiagram", "mindmap", "timeline", "journey", "gitGraph", "quadrantChart", "requirementDiagram", "sankey-beta", "xychart-beta", "block-beta", "packet-beta", "kanban", "architecture-beta", "C4Context", "zenuml", "radar-beta", "treemap-beta", "sankey", "xychart", "block", "packet" }) |w| if (r.word(w)) return r.badAt(at, "this kind of diagram is not drawn yet");
    return r.badAt(at, "the first word names no kind of diagram");
}

test {
    _ = @import("diagram_test.sig");
    _ = layered;
    _ = color;
    _ = scene;
    _ = rd;
    _ = charts;
    _ = svg;
}
