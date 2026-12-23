//! ts_rewrite (Layer 0, text search): tsquery_rewrite.c over the n-ary
//! query trees of tsquery_util.c (QT2QTN, QTNTernary, QTNSort,
//! QTNodeCompare, QTNEq, QTNCopy, QTNBinary, QTN2QT). Trees live in fixed
//! pools; a replaced subtree is left behind, unreferenced.
const std = @import("std");
const types = @import("types.sig");
const legacy_crc = @import("legacy_crc.sig");
const Error = types.Error;

pub fn Rewrite(comptime TS: type) type {
    return struct {
        const max_nodes = 1024;
        const max_children = 4096;
        const max_bytes = 8192;
        const depth_limit = 1000;
        pub const none: u16 = 0xffff;

        const Kind = TS.Kind;

        const QNode = struct {
            kind: Kind,
            distance: u16 = 0,
            weight: u8 = 0,
            prefix: bool = false,
            start: u32 = 0,
            len: u32 = 0,
            crc: i32 = 0,
            sign: u32 = 0,
            nochange: bool = false,
            kids: u32 = 0,
            nchild: u16 = 0,
        };

        /// The pools every tree of one ts_rewrite call shares.
        pub const Tree = struct {
            nodes: [max_nodes]QNode = undefined,
            count: usize = 0,
            kids: [max_children]u16 = undefined,
            kids_len: usize = 0,
            bytes: [max_bytes]u8 = undefined,
            bytes_len: usize = 0,
            control: ?*types.ExecutionControl = null,

            fn add(self: *Tree, n: QNode) Error!u16 {
                if (self.count == max_nodes) return error.ProgramLimitExceeded;
                self.nodes[self.count] = n;
                self.count += 1;
                return @intCast(self.count - 1);
            }

            fn reserve(self: *Tree, count: usize) Error!u32 {
                if (count > max_children - self.kids_len) return error.ProgramLimitExceeded;
                const start = self.kids_len;
                self.kids_len += count;
                return @intCast(start);
            }

            fn children(self: *Tree, id: u16) []u16 {
                const n = self.nodes[id];
                return self.kids[n.kids..][0..n.nchild];
            }

            fn word(self: *const Tree, id: u16) []const u8 {
                const n = self.nodes[id];
                return self.bytes[n.start..][0..n.len];
            }

            fn isOperand(self: *const Tree, id: u16) bool {
                return self.nodes[id].kind == .operand;
            }

            fn checkpoint(self: *Tree) Error!void {
                if (self.control) |active| try active.checkpoint();
            }
        };

        /// QT2QTN: child 0 is the right operand (the item after the
        /// operator in PostgreSQL's prefix order), child 1 the left.
        pub fn fromQuery(t: *Tree, query: *const TS.Query) Error!?u16 {
            const root = query.root orelse return null;
            return try convert(t, query, root, 0);
        }

        fn convert(t: *Tree, query: *const TS.Query, id: u16, depth: usize) Error!u16 {
            if (depth > depth_limit) return error.StatementTooComplex;
            const n = query.nodes[id];
            if (n.kind == .operand) {
                const text = query.bytes[n.start..][0..n.len];
                if (text.len > max_bytes - t.bytes_len) return error.ProgramLimitExceeded;
                @memcpy(t.bytes[t.bytes_len..][0..text.len], text);
                const crc: i32 = @bitCast(legacy_crc.legacyCrc32(text));
                const start = t.bytes_len;
                t.bytes_len += text.len;
                return t.add(.{ .kind = .operand, .weight = n.weight, .prefix = n.prefix, .start = @intCast(start), .len = @intCast(text.len), .crc = crc, .sign = @as(u32, 1) << @intCast(@as(u32, @bitCast(crc)) % 32) });
            }
            const count: u16 = if (n.kind == .not) 1 else 2;
            const kids = try t.reserve(count);
            const self = try t.add(.{ .kind = n.kind, .distance = n.distance, .kids = kids, .nchild = count });
            const right = try convert(t, query, n.right, depth + 1);
            t.kids[kids] = right;
            var sign = t.nodes[right].sign;
            if (count == 2) {
                const left = try convert(t, query, n.left, depth + 1);
                t.kids[kids + 1] = left;
                sign |= t.nodes[left].sign;
            }
            t.nodes[self].sign = sign;
            return self;
        }

        fn operatorNumber(kind: Kind) u8 {
            return switch (kind) {
                .not => 1,
                .@"and" => 2,
                .@"or" => 3,
                else => 4,
            };
        }

        /// tsCompareString without prefix: bytes, then length.
        fn compareWords(a: []const u8, b: []const u8) i8 {
            const common = @min(a.len, b.len);
            switch (std.mem.order(u8, a[0..common], b[0..common])) {
                .lt => return -1,
                .gt => return 1,
                .eq => {},
            }
            if (a.len == b.len) return 0;
            return if (a.len < b.len) -1 else 1;
        }

        /// QTNodeCompare.
        fn compare(t: *Tree, a: u16, b: u16, depth: usize) Error!i8 {
            if (depth > depth_limit) return error.StatementTooComplex;
            const p = t.nodes[a];
            const q = t.nodes[b];
            const p_operand = p.kind == .operand;
            if (p_operand != (q.kind == .operand)) return if (p_operand) 1 else -1;
            if (p_operand) {
                if (p.crc != q.crc) return if (p.crc > q.crc) -1 else 1;
                return compareWords(t.word(a), t.word(b));
            }
            const pn = operatorNumber(p.kind);
            const qn = operatorNumber(q.kind);
            if (pn != qn) return if (pn > qn) -1 else 1;
            if (p.nchild != q.nchild) return if (p.nchild > q.nchild) -1 else 1;
            for (0..p.nchild) |i| {
                const r = try compare(t, t.kids[p.kids + i], t.kids[q.kids + i], depth + 1);
                if (r != 0) return r;
            }
            if (p.kind == .phrase and p.distance != q.distance) return if (p.distance > q.distance) -1 else 1;
            return 0;
        }

        /// QTNEq.
        fn equal(t: *Tree, a: u16, b: u16) Error!bool {
            const sign = t.nodes[a].sign & t.nodes[b].sign;
            if (sign != t.nodes[a].sign or sign != t.nodes[b].sign) return false;
            return try compare(t, a, b, 0) == 0;
        }

        /// QTNSort: children of every non-phrase operator in order.
        pub fn sort(t: *Tree, id: u16, depth: usize) Error!void {
            if (depth > depth_limit) return error.StatementTooComplex;
            if (t.isOperand(id)) return;
            for (t.children(id)) |kid| try sort(t, kid, depth + 1);
            const n = t.nodes[id];
            if (n.nchild < 2 or n.kind == .phrase) return;
            const list = t.children(id);
            var i: usize = 1;
            while (i < list.len) : (i += 1) {
                const item = list[i];
                var j = i;
                while (j > 0 and try compare(t, list[j - 1], item, 0) > 0) : (j -= 1) list[j] = list[j - 1];
                list[j] = item;
            }
        }

        /// QTNTernary: nested ANDs (ORs) become one node's children.
        pub fn ternary(t: *Tree, id: u16, depth: usize) Error!void {
            if (depth > depth_limit) return error.StatementTooComplex;
            if (t.isOperand(id)) return;
            for (t.children(id)) |kid| try ternary(t, kid, depth + 1);
            const kind = t.nodes[id].kind;
            if (kind != .@"and" and kind != .@"or") return;
            var total: usize = 0;
            var nested = false;
            for (t.children(id)) |kid| {
                if (t.nodes[kid].kind == kind) {
                    total += t.nodes[kid].nchild;
                    nested = true;
                } else total += 1;
            }
            if (!nested) return;
            const start = try t.reserve(total);
            var at: usize = start;
            for (t.children(id)) |kid| {
                if (t.nodes[kid].kind == kind) {
                    for (t.children(kid)) |grandchild| {
                        t.kids[at] = grandchild;
                        at += 1;
                    }
                } else {
                    t.kids[at] = kid;
                    at += 1;
                }
            }
            t.nodes[id].kids = start;
            t.nodes[id].nchild = @intCast(total);
        }

        /// QTNCopy (marked QTN_NOCHANGE by the caller).
        fn copy(t: *Tree, id: u16, depth: usize) Error!u16 {
            if (depth > depth_limit) return error.StatementTooComplex;
            var n = t.nodes[id];
            if (n.kind == .operand) return t.add(n);
            const start = try t.reserve(n.nchild);
            const old = n.kids;
            n.kids = start;
            const self = try t.add(n);
            for (0..n.nchild) |i| {
                const kid = try copy(t, t.kids[old + i], depth + 1);
                t.kids[start + i] = kid;
            }
            return self;
        }

        fn copyMarked(t: *Tree, subs: ?u16) Error!?u16 {
            const source = subs orelse return null;
            const id = try copy(t, source, 0);
            t.nodes[id].nochange = true;
            return id;
        }

        /// findeq.
        fn findEq(t: *Tree, node: u16, ex: u16, subs: ?u16, found: *bool) Error!?u16 {
            const n = t.nodes[node];
            const e = t.nodes[ex];
            if ((n.sign & e.sign) != e.sign or (n.kind == .operand) != (e.kind == .operand)) return node;
            if (n.nochange) return node;
            if (n.kind != .operand) {
                if (n.kind != e.kind) return node;
                if (n.nchild == e.nchild) {
                    if (try equal(t, node, ex)) {
                        found.* = true;
                        return try copyMarked(t, subs);
                    }
                } else if (n.nchild > e.nchild and e.nchild > 0) {
                    var matched: [max_children]bool = undefined;
                    @memset(matched[0..n.nchild], false);
                    var nmatched: usize = 0;
                    var i: usize = 0;
                    var j: usize = 0;
                    while (i < n.nchild and j < e.nchild) {
                        const cmp = try compare(t, t.kids[n.kids + i], t.kids[e.kids + j], 0);
                        if (cmp == 0) {
                            matched[i] = true;
                            nmatched += 1;
                            i += 1;
                            j += 1;
                        } else if (cmp < 0) {
                            i += 1;
                        } else break;
                    }
                    if (nmatched == e.nchild) {
                        const start = try t.reserve(n.nchild - nmatched + 1);
                        var kept: usize = 0;
                        for (0..n.nchild) |k| {
                            if (matched[k]) continue;
                            t.kids[start + kept] = t.kids[n.kids + k];
                            kept += 1;
                        }
                        if (try copyMarked(t, subs)) |added| {
                            t.kids[start + kept] = added;
                            kept += 1;
                        }
                        t.nodes[node].kids = start;
                        t.nodes[node].nchild = @intCast(kept);
                        try sort(t, node, 0);
                        found.* = true;
                    }
                }
                return node;
            }
            if (n.crc != e.crc) return node;
            if (try equal(t, node, ex)) {
                found.* = true;
                return try copyMarked(t, subs);
            }
            return node;
        }

        /// dofindsubquery.
        fn find(t: *Tree, root_in: u16, ex: u16, subs: ?u16, found: *bool, depth: usize) Error!?u16 {
            if (depth > depth_limit) return error.StatementTooComplex;
            try t.checkpoint();
            const root = (try findEq(t, root_in, ex, subs, found)) orelse return null;
            const n = t.nodes[root];
            if (n.nochange or n.kind == .operand) return root;
            var kept: u16 = 0;
            for (0..n.nchild) |i| {
                const kid = t.kids[n.kids + i];
                if (try find(t, kid, ex, subs, found, depth + 1)) |result| {
                    t.kids[n.kids + kept] = result;
                    kept += 1;
                }
            }
            t.nodes[root].nchild = kept;
            if (kept == 0) return null;
            if (kept == 1 and n.kind != .not) return t.kids[n.kids];
            return root;
        }

        fn clearNoChange(t: *Tree, id: u16, depth: usize) Error!void {
            if (depth > depth_limit) return error.StatementTooComplex;
            t.nodes[id].nochange = false;
            if (t.isOperand(id)) return;
            for (t.children(id)) |kid| try clearNoChange(t, kid, depth + 1);
        }

        /// Prepares a tree for matching (QTNTernary, QTNSort).
        pub fn prepare(t: *Tree, id: u16) Error!void {
            try ternary(t, id, 0);
            try sort(t, id, 0);
        }

        /// findsubquery; a tree left for another pass is prepared again.
        pub fn substitute(t: *Tree, root: u16, ex: u16, subs: ?u16, again: bool) Error!?u16 {
            var found = false;
            const result = (try find(t, root, ex, subs, &found, 0)) orelse return null;
            if (again) {
                try clearNoChange(t, result, 0);
                try prepare(t, result);
            }
            return result;
        }

        /// QTNBinary: n-ary nodes nest to the left, the last child kept
        /// as the second operand of each step.
        fn binary(t: *Tree, id: u16, depth: usize) Error!void {
            if (depth > depth_limit) return error.StatementTooComplex;
            if (t.isOperand(id)) return;
            for (t.children(id)) |kid| try binary(t, kid, depth + 1);
            while (t.nodes[id].nchild > 2) {
                const n = t.nodes[id];
                const kids = try t.reserve(2);
                t.kids[kids] = t.kids[n.kids];
                t.kids[kids + 1] = t.kids[n.kids + 1];
                const nn = try t.add(.{ .kind = n.kind, .kids = kids, .nchild = 2, .sign = t.nodes[t.kids[n.kids]].sign | t.nodes[t.kids[n.kids + 1]].sign });
                t.kids[n.kids] = nn;
                t.kids[n.kids + 1] = t.kids[n.kids + n.nchild - 1];
                t.nodes[id].nchild -= 1;
            }
        }

        /// QTNBinary then QTN2QT into `query`.
        pub fn toQuery(t: *Tree, root: ?u16, query: *TS.Query) Error!void {
            query.count = 0;
            query.bytes_len = 0;
            query.root = null;
            const id = root orelse return;
            try binary(t, id, 0);
            query.root = try fill(t, id, query, 0);
        }

        fn fill(t: *Tree, id: u16, query: *TS.Query, depth: usize) Error!u16 {
            if (depth > depth_limit) return error.StatementTooComplex;
            if (query.count == query.nodes.len) return error.ProgramLimitExceeded;
            const n = t.nodes[id];
            const at: u16 = @intCast(query.count);
            query.count += 1;
            if (n.kind == .operand) {
                const text = t.word(id);
                if (text.len > query.bytes.len - query.bytes_len) return error.ProgramLimitExceeded;
                @memcpy(query.bytes[query.bytes_len..][0..text.len], text);
                query.nodes[at] = .{ .kind = .operand, .weight = n.weight, .prefix = n.prefix, .start = @intCast(query.bytes_len), .len = @intCast(text.len) };
                query.bytes_len += text.len;
                return at;
            }
            query.nodes[at] = .{ .kind = n.kind, .distance = n.distance };
            const right = try fill(t, t.kids[n.kids], query, depth + 1);
            query.nodes[at].right = right;
            if (n.nchild == 2) {
                const left = try fill(t, t.kids[n.kids + 1], query, depth + 1);
                query.nodes[at].left = left;
            }
            return at;
        }
    };
}
