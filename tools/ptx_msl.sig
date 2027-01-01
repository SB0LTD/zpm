//! Writes every kernel of a PTX file as Metal: ptx_msl FILE.ptx FOLDER
const std = @import("std");
const ptx_msl = @import("ptx_msl");

const Room = struct {
    var module: [8 << 20]u8 = undefined;
    var out: [4 << 20]u8 = undefined;
    var work: ptx_msl.Work = .{};
};
pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    var args = try init.minimal.args.iterateAllocator(fixed.allocator());
    _ = args.next();
    const from = args.next() orelse return error.NoFile;
    const to = args.next() orelse return error.NoFolder;
    const module = try std.Io.Dir.cwd().readFile(init.io, from, &Room.module);
    var folder = try std.Io.Dir.cwd().openDir(init.io, to, .{});
    var it: ptx_msl.Entries = .{ .rest = module };
    var bad: usize = 0;
    while (it.next()) |e| {
        const made = Room.work.translate(module, e, &Room.out) catch |err| {
            std.debug.print("{s}: {s} {s}\n", .{ e.name, @errorName(err), Room.work.trouble });
            bad += 1;
            continue;
        };
        var name: [128]u8 = undefined;
        try folder.writeFile(init.io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.metal", .{e.name}), .data = made.text });
        std.debug.print("{s}: {d} bytes, {d} deep, {d} shared{s}\n", .{ e.name, made.text.len, Room.work.deepest, made.shared, if (made.spills) " (spills)" else "" });
    }
    if (bad > 0) return error.Unknown;
}
