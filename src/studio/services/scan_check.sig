//! Run by hand: list the models the default folders on this computer hold.
//! Reads only.
const std = @import("std");
const inventory = @import("inventory.sig");
const sys = @import("sys.sig");
const text = @import("text.sig");

var scanner: inventory.Scanner = .{};
var rows: [2048]inventory.Model = undefined;
var arena_buf: [1024 * 1024]u8 = undefined;

pub fn main() !void {
    var arena: text.Arena = .{ .buf = &arena_buf };
    var buf: [6]inventory.Root = undefined;
    const roots = try inventory.defaultRoots(&buf, &arena, null);
    const t0 = sys.monotonicMs();
    const got = try scanner.scan(roots, &rows, &arena, null);
    std.debug.print("{d} models in {d} ms\n", .{ got.len, sys.monotonicMs() - t0 });
    for (roots) |r| std.debug.print("{t}: {t}, {d} models\n", .{ r.source, r.status, r.models });
    for (got) |m| std.debug.print("{s} [{s}] {t} {t} {t} {s} ctx {d}, {d} layers, {d} M values, {d} MB, parts {d}/{d}, template {}, projector {}\n", .{ m.id, m.quant, m.format, m.role, m.state, m.architecture, m.context, m.blocks, m.parameters / 1_000_000, m.size >> 20, m.parts_present, m.parts, m.chat_template, m.projector.len > 0 });
}
