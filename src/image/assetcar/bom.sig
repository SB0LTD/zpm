//! bom — Apple BOM ("Bill of Materials") store reader, zero-copy.
//!
//! Assets.car files are BOM stores. Everything in the store is big-endian:
//!
//!   header   "BOMStore", u32 version, u32 block count,
//!            u32 index offset, u32 index length,
//!            u32 variables offset, u32 variables length
//!   index    u32 count, then count x (u32 address, u32 length)  -- block table
//!   vars     u32 count, then count x (u32 block id, u8 name length, name)
//!
//! A named variable points at a block. A B-tree's block is
//!
//!   "tree", u32 version, u32 root block, u32 block size, u32 entry count,
//!   u8 flags
//!
//! and each node block is
//!
//!   u16 is_leaf, u16 count, u32 forward (next leaf), u32 backward,
//!   count x (u32 value block, u32 key block)
//!
//! In an inner node each entry's value is a child and its key is the last
//! key in that child; one more u32 after the entries is the rightmost child,
//! which holds the keys greater than every listed one. Leaves chain forward
//! in key order. Keys compare as bytes (memcmp, shorter prefix first); some
//! trees (BITMAPKEYS) store an integer in place of a key block id.
//!
//! Layer 0: pure computation, no allocator. All slices point into the caller's
//! mapped file.

pub const Error = error{
    NotBom,
    Truncated,
    BadBlock,
    BadTree,
    NoSuchVariable,
};

pub fn be32(b: []const u8, off: usize) u32 {
    return (@as(u32, b[off]) << 24) | (@as(u32, b[off + 1]) << 16) | (@as(u32, b[off + 2]) << 8) | @as(u32, b[off + 3]);
}

pub fn be16(b: []const u8, off: usize) u16 {
    return (@as(u16, b[off]) << 8) | @as(u16, b[off + 1]);
}

/// Byte-wise three-way compare: <0, 0, >0.
pub fn compareBytes(a: []const u8, b: []const u8) i32 {
    const n = if (a.len < b.len) a.len else b.len;
    for (a[0..n], b[0..n]) |x, y| {
        if (x != y) return if (x < y) -1 else 1;
    }
    if (a.len == b.len) return 0;
    return if (a.len < b.len) -1 else 1;
}

fn eqlBytes(a: []const u8, b: []const u8) bool {
    return compareBytes(a, b) == 0;
}

pub const Store = struct {
    data: []const u8,
    /// Block table entries (after the count).
    index: []const u8,
    block_count: u32,
    /// Variable records (after the count).
    vars: []const u8,
    var_count: u32,

    pub fn open(data: []const u8) Error!Store {
        if (data.len < 32 or !eqlBytes(data[0..8], "BOMStore")) return error.NotBom;
        const index_off: u64 = be32(data, 16);
        const vars_off: u64 = be32(data, 24);
        if (index_off + 4 > data.len or vars_off + 4 > data.len) return error.Truncated;
        const count = be32(data, @intCast(index_off));
        const index_end = index_off + 4 + @as(u64, count) * 8;
        if (index_end > data.len) return error.Truncated;
        const var_count = be32(data, @intCast(vars_off));
        return .{
            .data = data,
            .index = data[@intCast(index_off + 4)..@intCast(index_end)],
            .block_count = count,
            .vars = data[@intCast(vars_off + 4)..],
            .var_count = var_count,
        };
    }

    /// The bytes of block `id`. Block 0 is the null block.
    pub fn block(self: *const Store, id: u32) Error![]const u8 {
        if (id >= self.block_count) return error.BadBlock;
        const off = @as(usize, id) * 8;
        const addr: u64 = be32(self.index, off);
        const len: u64 = be32(self.index, off + 4);
        if (addr + len > self.data.len) return error.BadBlock;
        return self.data[@intCast(addr)..@intCast(addr + len)];
    }

    /// The block id of a named variable.
    pub fn variable(self: *const Store, name: []const u8) ?u32 {
        var p: usize = 0;
        var i: u32 = 0;
        while (i < self.var_count) : (i += 1) {
            if (self.vars.len - p < 5) return null;
            const id = be32(self.vars, p);
            const n = self.vars[p + 4];
            if (self.vars.len - p - 5 < n) return null;
            if (eqlBytes(self.vars[p + 5 ..][0..n], name)) return id;
            p += 5 + @as(usize, n);
        }
        return null;
    }

    /// The bytes of a named variable's block.
    pub fn variableBlock(self: *const Store, name: []const u8) Error![]const u8 {
        return self.block(self.variable(name) orelse return error.NoSuchVariable);
    }

    pub fn tree(self: *const Store, name: []const u8) Error!Tree {
        return Tree.open(self.*, self.variable(name) orelse return error.NoSuchVariable);
    }
};

/// A leaf entry: block ids of the key and the value.
pub const Entry = struct {
    key_id: u32,
    value_id: u32,
};

const Node = struct {
    bytes: []const u8,
    leaf: bool,
    count: u16,
    forward: u32,

    fn parse(b: []const u8) Error!Node {
        if (b.len < 12) return error.BadTree;
        const count = be16(b, 2);
        const leaf = be16(b, 0) != 0;
        if (12 + @as(usize, count) * 8 > b.len) return error.BadTree;
        return .{ .bytes = b, .leaf = leaf, .count = count, .forward = be32(b, 4) };
    }

    fn value(n: Node, i: usize) u32 {
        return be32(n.bytes, 12 + 8 * i);
    }

    fn key(n: Node, i: usize) u32 {
        return be32(n.bytes, 16 + 8 * i);
    }

    /// Rightmost child of an inner node, if present.
    fn tail(n: Node) ?u32 {
        const off = 12 + @as(usize, n.count) * 8;
        if (off + 4 > n.bytes.len) return null;
        const id = be32(n.bytes, off);
        return if (id == 0) null else id;
    }
};

const max_depth = 32;

pub const Tree = struct {
    store: Store,
    root: u32,
    block_size: u32,
    count: u32,
    flags: u8,

    pub fn open(store: Store, id: u32) Error!Tree {
        const b = try store.block(id);
        if (b.len < 21 or !eqlBytes(b[0..4], "tree")) return error.BadTree;
        return .{
            .store = store,
            .root = be32(b, 8),
            .block_size = be32(b, 12),
            .count = be32(b, 16),
            .flags = b[20],
        };
    }

    pub fn key(self: *const Tree, e: Entry) Error![]const u8 {
        return self.store.block(e.key_id);
    }

    pub fn value(self: *const Tree, e: Entry) Error![]const u8 {
        return self.store.block(e.value_id);
    }

    /// Iterates leaves left to right (ascending key order).
    pub fn iterator(self: *const Tree) Error!Iterator {
        var node = try Node.parse(try self.store.block(self.root));
        var depth: u32 = 0;
        while (!node.leaf) : (depth += 1) {
            if (depth >= max_depth) return error.BadTree;
            const child = if (node.count > 0) node.value(0) else (node.tail() orelse return error.BadTree);
            node = try Node.parse(try self.store.block(child));
        }
        return .{ .store = self.store, .node = node, .index = 0, .hops = 0 };
    }

    /// Finds the entry whose key block equals `want`, by descending the tree
    /// with binary search: O(log n) block reads.
    pub fn find(self: *const Tree, want: []const u8) Error!?Entry {
        var node = try Node.parse(try self.store.block(self.root));
        var depth: u32 = 0;
        while (!node.leaf) : (depth += 1) {
            if (depth >= max_depth) return error.BadTree;
            // First child whose last key >= want.
            var lo: usize = 0;
            var hi: usize = node.count;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const k = try self.store.block(node.key(mid));
                if (compareBytes(k, want) < 0) lo = mid + 1 else hi = mid;
            }
            const child = if (lo < node.count) node.value(lo) else (node.tail() orelse return null);
            node = try Node.parse(try self.store.block(child));
        }
        var lo: usize = 0;
        var hi: usize = node.count;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const k = try self.store.block(node.key(mid));
            const c = compareBytes(k, want);
            if (c == 0) return .{ .key_id = node.key(mid), .value_id = node.value(mid) };
            if (c < 0) lo = mid + 1 else hi = mid;
        }
        return null;
    }
};

pub const Iterator = struct {
    store: Store,
    node: Node,
    index: u16,
    hops: u32,

    pub fn next(it: *Iterator) Error!?Entry {
        while (true) {
            if (it.index < it.node.count) {
                const i = it.index;
                it.index += 1;
                return .{ .key_id = it.node.key(i), .value_id = it.node.value(i) };
            }
            if (it.node.forward == 0) return null;
            it.hops += 1;
            if (it.hops > it.store.block_count) return error.BadTree; // cycle guard
            it.node = try Node.parse(try it.store.block(it.node.forward));
            if (!it.node.leaf) return error.BadTree;
            it.index = 0;
        }
    }
};

// ── Test builder ───────────────────────────────────────────────────────────

/// Builds small BOM stores in a caller buffer, for tests: add blocks, name
/// some, then `finish`. Blocks are laid out after a 512-byte header area.
pub const Builder = struct {
    buf: []u8,
    len: usize,
    addrs: [256]u32 = undefined,
    lens: [256]u32 = undefined,
    nblocks: u32,
    names: [16][]const u8 = undefined,
    name_ids: [16]u32 = undefined,
    nnames: u32 = 0,

    pub fn init(buf: []u8) Builder {
        var b: Builder = .{ .buf = buf, .len = 512, .nblocks = 1 };
        b.addrs[0] = 0;
        b.lens[0] = 0;
        @memset(buf[0..512], 0);
        return b;
    }

    pub fn add(b: *Builder, bytes: []const u8) u32 {
        const id = b.nblocks;
        @memcpy(b.buf[b.len..][0..bytes.len], bytes);
        b.addrs[id] = @intCast(b.len);
        b.lens[id] = @intCast(bytes.len);
        b.len += bytes.len;
        b.nblocks += 1;
        return id;
    }

    pub fn name(b: *Builder, n: []const u8, id: u32) void {
        b.names[b.nnames] = n;
        b.name_ids[b.nnames] = id;
        b.nnames += 1;
    }

    /// Adds a one-leaf tree over `count` (key id, value id) pairs and
    /// returns the tree block id.
    pub fn leafTree(b: *Builder, keys: []const u32, values: []const u32) u32 {
        var node: [12 + 8 * 64]u8 = undefined;
        putBe16(&node, 0, 1);
        putBe16(&node, 2, @intCast(keys.len));
        putBe32(&node, 4, 0);
        putBe32(&node, 8, 0);
        for (keys, values, 0..) |k, v, i| {
            putBe32(&node, 12 + 8 * i, v);
            putBe32(&node, 16 + 8 * i, k);
        }
        const leaf = b.add(node[0 .. 12 + 8 * keys.len]);
        var t: [21]u8 = undefined;
        @memcpy(t[0..4], "tree");
        putBe32(&t, 4, 1);
        putBe32(&t, 8, leaf);
        putBe32(&t, 12, 4096);
        putBe32(&t, 16, @intCast(keys.len));
        t[20] = 0;
        return b.add(&t);
    }

    pub fn finish(b: *Builder) []const u8 {
        const index_off = b.len;
        putBe32(b.buf, b.len, b.nblocks);
        b.len += 4;
        for (0..b.nblocks) |i| {
            putBe32(b.buf, b.len, b.addrs[i]);
            putBe32(b.buf, b.len + 4, b.lens[i]);
            b.len += 8;
        }
        const vars_off = b.len;
        putBe32(b.buf, b.len, b.nnames);
        b.len += 4;
        for (0..b.nnames) |i| {
            putBe32(b.buf, b.len, b.name_ids[i]);
            b.buf[b.len + 4] = @intCast(b.names[i].len);
            @memcpy(b.buf[b.len + 5 ..][0..b.names[i].len], b.names[i]);
            b.len += 5 + b.names[i].len;
        }
        @memcpy(b.buf[0..8], "BOMStore");
        putBe32(b.buf, 8, 1);
        putBe32(b.buf, 12, b.nblocks);
        putBe32(b.buf, 16, @intCast(index_off));
        putBe32(b.buf, 20, @intCast(vars_off - index_off));
        putBe32(b.buf, 24, @intCast(vars_off));
        putBe32(b.buf, 28, @intCast(b.len - vars_off));
        return b.buf[0..b.len];
    }
};

pub fn putBe32(b: []u8, off: usize, v: u32) void {
    b[off] = @truncate(v >> 24);
    b[off + 1] = @truncate(v >> 16);
    b[off + 2] = @truncate(v >> 8);
    b[off + 3] = @truncate(v);
}

pub fn putBe16(b: []u8, off: usize, v: u16) void {
    b[off] = @truncate(v >> 8);
    b[off + 1] = @truncate(v);
}

// ── Tests ──────────────────────────────────────────────────────────────────

const std = @import("std");

test "store blocks, variables and a leaf tree" {
    var buf: [4096]u8 = undefined;
    var b = Builder.init(&buf);
    const k1 = b.add("apple");
    const v1 = b.add("A");
    const k2 = b.add("banana");
    const v2 = b.add("B");
    const t = b.leafTree(&.{ k1, k2 }, &.{ v1, v2 });
    b.name("FRUIT", t);
    const data = b.finish();

    const s = try Store.open(data);
    const tree = try s.tree("FRUIT");
    try std.testing.expectEqual(@as(u32, 2), tree.count);
    const e = (try tree.find("banana")).?;
    try std.testing.expectEqualStrings("B", try tree.value(e));
    try std.testing.expect((try tree.find("cherry")) == null);
    try std.testing.expect((try tree.find("a")) == null);

    var it = try tree.iterator();
    try std.testing.expectEqualStrings("apple", try tree.key((try it.next()).?));
    try std.testing.expectEqualStrings("banana", try tree.key((try it.next()).?));
    try std.testing.expect((try it.next()) == null);
    try std.testing.expectError(error.NoSuchVariable, s.tree("NOPE"));
    try std.testing.expectError(error.NotBom, Store.open("BOMStorX" ++ [_]u8{0} ** 32));
}

test "inner nodes route by last key and the rightmost child" {
    var buf: [4096]u8 = undefined;
    var b = Builder.init(&buf);
    var keys: [6]u32 = undefined;
    var vals: [6]u32 = undefined;
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    for (names, 0..) |n, i| {
        keys[i] = b.add(n);
        vals[i] = b.add(n);
    }
    // Three leaves of two, chained forward.
    var leaf_ids: [3]u32 = undefined;
    var li: usize = 3;
    var next: u32 = 0;
    while (li > 0) {
        li -= 1;
        var node: [28]u8 = undefined;
        putBe16(&node, 0, 1);
        putBe16(&node, 2, 2);
        putBe32(&node, 4, next);
        putBe32(&node, 8, 0);
        for (0..2) |j| {
            putBe32(&node, 12 + 8 * j, vals[li * 2 + j]);
            putBe32(&node, 16 + 8 * j, keys[li * 2 + j]);
        }
        leaf_ids[li] = b.add(&node);
        next = leaf_ids[li];
    }
    // Root: two keyed children + rightmost child.
    var root: [32]u8 = undefined;
    putBe16(&root, 0, 0);
    putBe16(&root, 2, 2);
    putBe32(&root, 4, 0);
    putBe32(&root, 8, 0);
    putBe32(&root, 12, leaf_ids[0]);
    putBe32(&root, 16, keys[1]);
    putBe32(&root, 20, leaf_ids[1]);
    putBe32(&root, 24, keys[3]);
    putBe32(&root, 28, leaf_ids[2]);
    const root_id = b.add(&root);
    var t: [21]u8 = undefined;
    @memcpy(t[0..4], "tree");
    putBe32(&t, 4, 1);
    putBe32(&t, 8, root_id);
    putBe32(&t, 12, 4096);
    putBe32(&t, 16, 6);
    t[20] = 0;
    b.name("T", b.add(&t));
    const s = try Store.open(b.finish());
    const tree = try s.tree("T");
    for (names) |n| {
        const e = (try tree.find(n)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(n, try tree.value(e));
    }
    try std.testing.expect((try tree.find("g")) == null);
    var it = try tree.iterator();
    var count: usize = 0;
    while (try it.next()) |e| : (count += 1) {
        try std.testing.expectEqualStrings(names[count], try tree.key(e));
    }
    try std.testing.expectEqual(@as(usize, 6), count);
}
