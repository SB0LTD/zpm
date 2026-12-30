//! The VMD's domain against a simulated PCI tree (vmd_fake.sig).
const std = @import("std");
const t = std.testing;
const vmd = @import("vmd.sig");
const Tree = @import("vmd_fake.sig").Tree;
const Domain = vmd.Domain(Tree);

const NVME_BARS = [6]Tree.Bar{ .{ .size = 0x4000, .wide = true }, .{}, .{}, .{}, .{}, .{} };

fn domain(tree: *Tree) Domain {
    return .{ .io = tree, .config_bytes = tree.config_bytes, .window = tree.window, .window_bytes = tree.window_bytes };
}
fn clean(tree: *Tree) !void {
    if (tree.unread) |u| tree.wrong = tree.wrong orelse blk: {
        tree.detail = u;
        break :blk "a posted write that was not read back";
    };
    if (tree.wrong) |w| {
        std.debug.print("the tree says: {s} ({x})\n", .{ w, tree.detail });
        return error.TestUnexpectedResult;
    }
}
/// Every found device is reached at both ends of its registers, and may
/// reach memory.
fn reached(tree: *Tree, d: *Domain, i: usize, node: usize, bar: usize) !void {
    const f = d.found[i];
    for ([_]u64{ f.base, f.base + f.size - 1 }) |a| {
        const c = tree.claim(a) orelse return error.NotReached;
        try t.expectEqual(node, c.node);
        try t.expectEqual(bar, c.bar);
    }
    try t.expect(tree.masters(node));
    try t.expectEqual(tree.nodes[node].id, tree.read32(f.config));
}

test "a Tiger Lake laptop: a root port asleep, its NVMe drive behind it" {
    var nodes = [_]Tree.Node{
        .{ .dev = 6, .is_bridge = true, .id = 0x9a09_8086, .asleep = true, .slot = (2 << 19) | 0x40 },
        .{ .parent = 0, .bars = NVME_BARS },
    };
    var tree = Tree{ .nodes = &nodes };
    tree.build();
    var d = domain(&tree);
    try d.scan(5_000_000);
    try t.expectEqual(1, d.count);
    try t.expectEqual(1, d.bridges);
    try t.expectEqual(vmd.Kind.nvme, d.found[0].kind);
    try t.expectEqual(0x15b7, d.found[0].vendor);
    try t.expectEqual(0x5002, d.found[0].device);
    try t.expectEqual(1, d.found[0].bus);
    try t.expectEqual(0x4000, d.found[0].size);
    try t.expectEqual(2, d.found[0].above.slot);
    try t.expect(d.found[0].above.maybe and !d.found[0].above.external);
    try reached(&tree, &d, 0, 1, 0);
    try clean(&tree);
    // Again (after a resume), the same.
    const was = d.found[0];
    try d.scan(5_000_000);
    try t.expectEqual(was, d.found[0]);
    try reached(&tree, &d, 0, 1, 0);
    d.stopDma(d.found[0].config);
    try t.expect(!tree.masters(1));
    try t.expect(tree.claim(was.base) == null);
    try clean(&tree);
}

test "bus numbers that start at 0x80 and 0xe0" {
    for ([_]u32{ 0x100, 0x200 }, [_]u8{ 0x81, 0xe1 }) |setting, bus| {
        var nodes = [_]Tree.Node{
            .{ .dev = 6, .is_bridge = true },
            .{ .parent = 0, .bars = NVME_BARS },
        };
        var tree = Tree{ .nodes = &nodes, .vmconfig = setting };
        tree.build();
        var d = domain(&tree);
        try d.scan(5_000_000);
        try t.expectEqual(1, d.count);
        try t.expectEqual(bus, d.found[0].bus);
        try t.expectEqual(1 << 20, d.found[0].config);
        try reached(&tree, &d, 0, 1, 0);
        try clean(&tree);
    }
}

test "several ports, extra BARs, a SATA controller beside them, a switch" {
    var nodes = [_]Tree.Node{
        .{ .dev = 6, .func = 0, .multi = true, .is_bridge = true },
        .{ .dev = 6, .func = 2, .is_bridge = true }, // (nothing in it)
        .{ .dev = 23, .class = 0x010601, .id = 0xa0d3_8086, .bars = .{ .{ .size = 0x8 << 10 }, .{ .size = 0x100 }, .{ .size = 8, .io = true }, .{ .size = 4, .io = true }, .{ .size = 32, .io = true }, .{ .size = 0x800 } } },
        .{ .dev = 29, .is_bridge = true },
        .{ .parent = 0, .id = 0xa808_144d, .bars = .{ .{ .size = 0x4000, .wide = true }, .{}, .{ .size = 256, .io = true }, .{}, .{ .size = 0x20_0000, .wide = true }, .{} } },
        // A switch with a drive on each of two ports.
        .{ .parent = 3, .is_bridge = true },
        .{ .parent = 5, .dev = 1, .is_bridge = true },
        .{ .parent = 5, .dev = 2, .is_bridge = true },
        .{ .parent = 6, .id = 0x0001_1c5c, .bars = NVME_BARS },
        .{ .parent = 7, .id = 0x0002_1c5c, .bars = .{ .{ .size = 0x10_0000, .wide = true }, .{}, .{}, .{}, .{}, .{} } },
        // Something else is left alone.
        .{ .dev = 30, .class = 0x088000, .id = 0x1234_8086, .bars = .{ .{ .size = 0x1000 }, .{}, .{}, .{}, .{}, .{} } },
    };
    var tree = Tree{ .nodes = &nodes };
    tree.build();
    nodes[10].regs[1] = 0x0010_0000; // (its decoding is off)
    var d = domain(&tree);
    try d.scan(5_000_000);
    try t.expectEqual(4, d.count);
    const expected = [_][2]usize{ .{ 4, 0 }, .{ 2, 5 }, .{ 8, 0 }, .{ 9, 0 } };
    for (expected, 0..) |x, i| try reached(&tree, &d, i, x[0], x[1]);
    try t.expectEqual(vmd.Kind.ahci, d.found[1].kind);
    try t.expectEqual(0x800, d.found[1].size);
    try clean(&tree);
}

test "a drive that answers late is waited for; an empty port is not" {
    var nodes = [_]Tree.Node{
        .{ .dev = 6, .is_bridge = true },
        .{ .parent = 0, .bars = NVME_BARS, .slow = 400_000 },
        .{ .dev = 7, .is_bridge = true },
    };
    var tree = Tree{ .nodes = &nodes };
    tree.build();
    var d = domain(&tree);
    var from = tree.now;
    try d.scan(5_000_000);
    try t.expectEqual(1, d.count);
    try t.expect(tree.now - from < 700_000);
    try reached(&tree, &d, 0, 1, 0);
    try clean(&tree);
    // Never: a second, or the caller's limit.
    nodes[1].slow = 1 << 40;
    nodes[1].numbered_at = null;
    tree.build();
    from = tree.now;
    try d.scan(5_000_000);
    try t.expectEqual(0, d.count);
    try t.expect(tree.now - from < 1_100_000);
    from = tree.now;
    try d.scan(200_000);
    try t.expect(tree.now - from < 300_000);
    try clean(&tree);
}

test "no room for a drive's registers" {
    var nodes = [_]Tree.Node{
        .{ .dev = 6, .is_bridge = true },
        .{ .parent = 0, .bars = .{ .{ .size = 0x400_0000, .wide = true }, .{}, .{}, .{}, .{}, .{} } },
        .{ .dev = 7, .is_bridge = true },
        .{ .parent = 2, .bars = NVME_BARS, .id = 0x0001_1c5c },
    };
    var tree = Tree{ .nodes = &nodes };
    tree.build();
    var d = domain(&tree);
    try d.scan(5_000_000);
    try t.expectEqual(1, d.unplaced);
    try t.expectEqual(1, d.count);
    try reached(&tree, &d, 0, 3, 0);
    try clean(&tree);
}

test "buses run out, and windows that cannot be used" {
    var nodes = [_]Tree.Node{
        .{ .dev = 6, .is_bridge = true },
        .{ .parent = 0, .bars = NVME_BARS },
        .{ .dev = 7, .is_bridge = true },
        .{ .parent = 2, .bars = NVME_BARS },
    };
    var tree = Tree{ .nodes = &nodes, .config_bytes = 2 << 20 };
    tree.build();
    var d = domain(&tree);
    try d.scan(5_000_000); // (buses 0 and 1 only)
    try t.expectEqual(1, d.count);
    try reached(&tree, &d, 0, 1, 0);
    try clean(&tree);
    d.window = 0;
    try t.expectError(error.Unsupported, d.scan(5_000_000));
    d.window = 0x60_3d00_0000;
    try t.expectError(error.Unsupported, d.scan(5_000_000));
    try t.expectEqualStrings("a memory window above 4 GiB", d.why);
    tree.gone = true;
    try t.expectError(error.Gone, d.scan(5_000_000));
}

test "two root buses that share the windows (Arrow Lake)" {
    var nodes = [_]Tree.Node{
        .{ .dev = 6, .is_bridge = true },
        .{ .parent = 0, .bars = NVME_BARS },
        .{ .root = 1, .dev = 1, .is_bridge = true },
        .{ .parent = 2, .root = 1, .bars = NVME_BARS, .id = 0x0001_1c5c },
    };
    var tree = Tree{ .nodes = &nodes, .vmconfig = 0x300, .ranges = .{ 0xefe0, 0xfff0 }, .split = 16 << 20 };
    tree.build();
    var d = domain(&tree);
    try d.scan(5_000_000);
    try t.expectEqual(2, d.count);
    try t.expectEqual(0xe1, d.found[0].bus);
    try t.expectEqual(0xf1, d.found[1].bus);
    try t.expect(d.found[1].base >= tree.window + (16 << 20));
    try reached(&tree, &d, 0, 1, 0);
    try reached(&tree, &d, 1, 3, 0);
    try clean(&tree);
    tree.split = 0;
    try t.expectError(error.Unsupported, d.scan(5_000_000));
    tree.split = 16 << 20;
    tree.ranges[1] = 0x10f0;
    try t.expectError(error.Unsupported, d.scan(5_000_000));
}

test "which functions are VMDs" {
    try t.expect(vmd.isVmd(0x8086, 0x9a0b));
    try t.expect(vmd.isVmd(0x8086, 0x467f));
    try t.expect(!vmd.isVmd(0x8086, 0x28c1));
    try t.expect(!vmd.isVmd(0x15b7, 0x9a0b));
}
