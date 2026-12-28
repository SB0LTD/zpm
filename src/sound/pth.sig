//! Numbers out of a PyTorch file (".pth"): a zip whose parts are stored as
//! they are, with a Python pickle that says which numbers have which name.
//!
//! A pickle is a program for a small stack machine, and Python's own reader
//! would call whatever it names. This one calls nothing: it knows the few
//! words that a table of tensors is written with, five names of functions,
//! which it plays itself, and refuses the file at anything else. Every length
//! and place is checked against the file before it is used.
//!
//! The zip: PKWARE APPNOTE 6.3; the pickle: Python's Lib/pickletools.py.
//! No heap: `File` is large, keep it static.
const std = @import("std");

pub const Error = error{
    /// Not such a file, or cut off.
    NotTorch,
    /// Something this reader does not know, or does not want to.
    Refused,
    /// More tensors, names or steps than there is room for.
    TooMany,
};

pub const Kind = enum { f32, f16, bf16, f64, i32, i64 };
fn width(k: Kind) u64 {
    return switch (k) {
        .f32, .i32 => 4,
        .f16, .bf16 => 2,
        .f64, .i64 => 8,
    };
}

pub const Tensor = struct {
    name: []const u8 = "",
    kind: Kind = .f32,
    dims: usize = 0,
    shape: [4]u64 = @splat(1),
    values: u64 = 0,
    bytes: []const u8 = "",
    /// The last two dimensions lie the other way round: columns first. Only
    /// `findTurned` gives such a one.
    turned: bool = false,
};

const max_tensors = 1024;
const max_parts = 2048;
const max_memo = 32768;
const max_values = 65536;
const max_stack = 8192;

const Function = enum { ordered_dict, tensor, parameter };
const Range = struct { from: u32, n: u32 };
const Storage = struct { kind: Kind, bytes: []const u8 };

const Value = union(enum) {
    /// Known, but of no use here.
    nothing,
    mark,
    int: i64,
    text: []const u8,
    tuple: Range,
    function: Function,
    kind: Kind,
    storage: Storage,
    /// Position in `tensors`, whose name comes later.
    tensor: u32,
};

pub const File = struct {
    bytes: []const u8 = "",
    tensors: [max_tensors]Tensor = undefined,
    count: usize = 0,
    /// The samples a second that a file of a voice names beside its tensors
    /// under "sr", as "48k" or as 48000; 0: it names none.
    rate: u32 = 0,

    /// Parts called ".../data/NUMBER".
    parts: [max_parts][]const u8 = undefined,
    has: [max_parts]bool = undefined,
    values: [max_values]Value = undefined,
    used: usize = 0,
    memo: [max_memo]Value = undefined,
    memo_n: usize = 0,
    stack: [max_stack]Value = undefined,
    high: usize = 0,

    /// The bytes stay where they are as long as this is used.
    pub fn open(self: *File, bytes: []const u8) Error!void {
        self.bytes = bytes;
        self.count = 0;
        self.rate = 0;
        self.used = 0;
        self.high = 0;
        self.memo_n = 0;
        @memset(&self.has, false);
        const words = try self.unzip();
        try self.play(words);
        // A tensor that got no name can not be asked for; but a file may be
        // just one tensor, whose name is "".
        if (self.count == 1) return;
        for (self.tensors[0..self.count]) |*t| if (t.name.len == 0) return error.Refused;
    }

    pub fn find(self: *const File, name: []const u8) ?*const Tensor {
        const t = self.called(name) orelse return null;
        return if (t.turned) null else t;
    }
    /// One whose last two dimensions lie the other way round.
    pub fn findTurned(self: *const File, name: []const u8) ?*const Tensor {
        const t = self.called(name) orelse return null;
        return if (t.turned) t else null;
    }
    fn called(self: *const File, name: []const u8) ?*const Tensor {
        for (self.tensors[0..self.count]) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    // ── The zip ─────────────────────────────────────────────────────────────

    fn short(b: []const u8, at: usize) u16 {
        return std.mem.readInt(u16, b[at..][0..2], .little);
    }
    fn long(b: []const u8, at: usize) u32 {
        return std.mem.readInt(u32, b[at..][0..4], .little);
    }

    /// The pickle's bytes; the numbers' go to `parts`.
    fn unzip(self: *File) Error![]const u8 {
        const b = self.bytes;
        const end_size = 22;
        if (b.len < end_size) return error.NotTorch;
        // The last record, behind it at most a comment of 64 KiB.
        var end = b.len - end_size;
        const first = end -| 65535;
        while (true) : (end -= 1) {
            if (long(b, end) == 0x06054b50 and end + end_size + short(b, end + 20) == b.len) break;
            if (end == first) return error.NotTorch;
        }
        const n = short(b, end + 10);
        const list_size = long(b, end + 12);
        const list_at = long(b, end + 16);
        if (short(b, end + 4) != 0 or short(b, end + 6) != 0 or short(b, end + 8) != n) return error.Refused;
        // These would mean that the real numbers stand in a larger record.
        if (n == 0xffff or list_size == 0xffffffff or list_at == 0xffffffff) return error.Refused;
        if (list_at > end or list_size > end - list_at) return error.NotTorch;
        const list = b[list_at..][0..list_size];
        var words: ?[]const u8 = null;
        var at: usize = 0;
        for (0..n) |_| {
            if (list.len - at < 46 or long(list, at) != 0x02014b50) return error.NotTorch;
            const head = list[at..];
            const name_len = short(head, 28);
            const whole = 46 + @as(usize, name_len) + short(head, 30) + short(head, 32);
            if (head.len < whole) return error.NotTorch;
            at += whole;
            const name = head[46..][0..name_len];
            const size = long(head, 24);
            const place = long(head, 42);
            // Secret or squeezed parts, or sizes that stand elsewhere.
            if (short(head, 8) & 1 != 0 or short(head, 10) != 0 or long(head, 20) != size or size == 0xffffffff or place == 0xffffffff) return error.Refused;
            if (place > list_at or list_at - place < 30 or long(b, place) != 0x04034b50) return error.NotTorch;
            const from = @as(usize, place) + 30 + short(b, place + 26) + short(b, place + 28);
            if (from > list_at or size > list_at - from) return error.NotTorch;
            const part = b[from..][0..size];
            const cut = (std.mem.indexOfScalar(u8, name, '/') orelse continue) + 1;
            const inner = name[cut..];
            if (std.mem.eql(u8, inner, "data.pkl")) {
                if (words != null) return error.Refused;
                words = part;
            } else if (std.mem.eql(u8, inner, "byteorder")) {
                if (!std.mem.eql(u8, part, "little")) return error.Refused;
            } else if (std.mem.startsWith(u8, inner, "data/")) {
                const key = try number(inner[5..]);
                if (self.has[key]) return error.Refused;
                self.has[key] = true;
                self.parts[key] = part;
            }
        }
        return words orelse error.NotTorch;
    }
    fn number(text: []const u8) Error!usize {
        if (text.len == 0 or text.len > 6) return error.Refused;
        var x: usize = 0;
        for (text) |c| {
            if (c < '0' or c > '9') return error.Refused;
            x = x * 10 + (c - '0');
        }
        if (x >= max_parts) return error.TooMany;
        return x;
    }

    // ── The pickle ──────────────────────────────────────────────────────────

    fn push(self: *File, v: Value) Error!void {
        if (self.high == max_stack) return error.TooMany;
        self.stack[self.high] = v;
        self.high += 1;
    }
    fn pop(self: *File) Error!Value {
        if (self.high == 0 or self.stack[self.high - 1] == .mark) return error.Refused;
        self.high -= 1;
        return self.stack[self.high];
    }
    /// What lies above the last mark, and the mark away.
    fn popMark(self: *File) Error![]Value {
        var i = self.high;
        while (i != 0) {
            i -= 1;
            if (self.stack[i] == .mark) {
                const above = self.stack[i + 1 .. self.high];
                self.high = i;
                return above;
            }
        }
        return error.Refused;
    }
    fn tuple(self: *File, items: []const Value) Error!Value {
        if (items.len > max_values - self.used) return error.TooMany;
        @memcpy(self.values[self.used..][0..items.len], items);
        defer self.used += items.len;
        return .{ .tuple = .{ .from = @intCast(self.used), .n = @intCast(items.len) } };
    }
    fn membersOf(self: *const File, v: Value) Error![]const Value {
        return if (v == .tuple) self.values[v.tuple.from..][0..v.tuple.n] else error.Refused;
    }

    fn play(self: *File, words: []const u8) Error!void {
        var r: Words = .{ .b = words };
        while (true) switch (try r.byte()) {
            0x80 => if (try r.byte() > 5) return error.Refused,
            '.' => {
                // Exactly the finished table is left.
                if (self.high != 1) return error.Refused;
                return;
            },
            '(' => try self.push(.mark),
            // None, no, yes, an empty dict and an empty list.
            'N', 0x89, 0x88, '}', ']' => try self.push(.nothing),
            ')' => try self.push(try self.tuple(&.{})),
            'K' => try self.push(.{ .int = try r.byte() }),
            'M' => try self.push(.{ .int = std.mem.readInt(u16, (try r.take(2))[0..2], .little) }),
            'J' => try self.push(.{ .int = std.mem.readInt(i32, (try r.take(4))[0..4], .little) }),
            0x8a => {
                const n = try r.byte();
                if (n > 8) return error.Refused;
                var whole: i64 = 0;
                const raw = try r.take(n);
                for (raw, 0..) |c, i| whole |= @bitCast(@as(u64, c) << @intCast(8 * i));
                if (n != 0 and n < 8 and raw[n - 1] & 0x80 != 0) whole |= @bitCast(~@as(u64, 0) << @intCast(8 * @as(u6, @intCast(n))));
                try self.push(.{ .int = whole });
            },
            'G' => {
                _ = try r.take(8);
                try self.push(.nothing);
            },
            'X' => {
                const n = std.mem.readInt(u32, (try r.take(4))[0..4], .little);
                const text = try r.take(n);
                if (!std.unicode.utf8ValidateSlice(text)) return error.Refused;
                try self.push(.{ .text = text });
            },
            0x8c => {
                const text = try r.take(try r.byte());
                if (!std.unicode.utf8ValidateSlice(text)) return error.Refused;
                try self.push(.{ .text = text });
            },
            'c' => try self.push(try known(try r.line(), try r.line())),
            'q' => try self.keep(try r.byte()),
            'r' => try self.keep(std.mem.readInt(u32, (try r.take(4))[0..4], .little)),
            'h' => try self.push(try self.kept(try r.byte())),
            'j' => try self.push(try self.kept(std.mem.readInt(u32, (try r.take(4))[0..4], .little))),
            't' => {
                const above = try self.popMark();
                try self.push(try self.tuple(above));
            },
            0x85, 0x86, 0x87 => |op| {
                const n = @as(usize, op) - 0x84;
                if (self.high < n) return error.Refused;
                const top = self.stack[self.high - n .. self.high];
                for (top) |v| if (v == .mark) return error.Refused;
                const v = try self.tuple(top);
                self.high -= n;
                try self.push(v);
            },
            'Q' => {
                const v = try self.membersOf(try self.pop());
                if (v.len != 5 or v[0] != .text or v[1] != .kind or v[2] != .text or v[4] != .int or !std.mem.eql(u8, v[0].text, "storage")) return error.Refused;
                const key = try number(v[2].text);
                if (!self.has[key]) return error.NotTorch;
                const part = self.parts[key];
                if (v[4].int < 0 or part.len != (std.math.mul(u64, @intCast(v[4].int), width(v[1].kind)) catch return error.NotTorch)) return error.NotTorch;
                try self.push(.{ .storage = .{ .kind = v[1].kind, .bytes = part } });
            },
            'R' => {
                const arguments = try self.membersOf(try self.pop());
                const f = try self.pop();
                if (f != .function) return error.Refused;
                try self.push(try self.call(f.function, arguments));
            },
            // Attributes of the table: of no use here.
            'b', 'a' => _ = try self.pop(),
            'e' => _ = try self.popMark(),
            's' => {
                const v = try self.pop();
                try self.named(try self.pop(), v);
            },
            'u' => {
                const above = try self.popMark();
                if (above.len % 2 != 0) return error.Refused;
                var i: usize = 0;
                while (i < above.len) : (i += 2) try self.named(above[i], above[i + 1]);
            },
            else => return error.Refused,
        };
    }
    fn keep(self: *File, i: usize) Error!void {
        if (i >= max_memo) return error.TooMany;
        if (self.high == 0 or self.stack[self.high - 1] == .mark) return error.Refused;
        // Marked as filled by the order: a pickle numbers them one by one.
        if (i > self.memo_n) return error.Refused;
        self.memo[i] = self.stack[self.high - 1];
        self.memo_n = @max(self.memo_n, i + 1);
    }
    fn kept(self: *const File, i: usize) Error!Value {
        return if (i < self.memo_n) self.memo[i] else error.Refused;
    }

    fn known(module: []const u8, name: []const u8) Error!Value {
        const names = [_]struct { []const u8, []const u8, Value }{
            .{ "collections", "OrderedDict", .{ .function = .ordered_dict } },
            .{ "torch._utils", "_rebuild_tensor_v2", .{ .function = .tensor } },
            .{ "torch._utils", "_rebuild_parameter", .{ .function = .parameter } },
            .{ "torch", "FloatStorage", .{ .kind = .f32 } },
            .{ "torch", "HalfStorage", .{ .kind = .f16 } },
            .{ "torch", "BFloat16Storage", .{ .kind = .bf16 } },
            .{ "torch", "DoubleStorage", .{ .kind = .f64 } },
            .{ "torch", "IntStorage", .{ .kind = .i32 } },
            .{ "torch", "LongStorage", .{ .kind = .i64 } },
        };
        for (names) |x| if (std.mem.eql(u8, x[0], module) and std.mem.eql(u8, x[1], name)) return x[2];
        return error.Refused;
    }
    fn call(self: *File, f: Function, v: []const Value) Error!Value {
        switch (f) {
            .ordered_dict => return if (v.len == 0) .nothing else error.Refused,
            .parameter => return if (v.len >= 1 and v[0] == .tensor) v[0] else error.Refused,
            .tensor => {
                // storage, first number, shape, steps, two that do not matter
                if (v.len < 4 or v[0] != .storage or v[1] != .int or v[1].int < 0) return error.Refused;
                const shape = try self.membersOf(v[2]);
                const steps = try self.membersOf(v[3]);
                if (shape.len > 4 or steps.len != shape.len) return error.Refused;
                var t: Tensor = .{ .kind = v[0].storage.kind, .dims = shape.len, .values = 1 };
                for (shape, steps) |x, y| if (x != .int or y != .int or x.int < 0) return error.Refused;
                const last = shape.len -| 1;
                t.turned = shape.len >= 2 and shape[last].int > 1 and shape[last - 1].int > 1 and
                    steps[last - 1].int == 1 and steps[last].int == shape[last - 1].int;
                var i = shape.len;
                while (i != 0) {
                    i -= 1;
                    // Only numbers that lie one after the other.
                    const settled = t.turned and i + 2 >= shape.len;
                    if (!settled and shape[i].int != 1 and steps[i].int != @as(i64, @intCast(t.values))) return error.Refused;
                    t.shape[i] = @intCast(shape[i].int);
                    t.values = std.math.mul(u64, t.values, t.shape[i]) catch return error.NotTorch;
                    if (t.values > std.math.maxInt(i64)) return error.NotTorch;
                }
                const size = width(t.kind);
                const all = v[0].storage.bytes;
                const from: u64 = @intCast(v[1].int);
                if (from > all.len / size or t.values > all.len / size - from) return error.NotTorch;
                t.bytes = all[@intCast(from * size)..][0..@intCast(t.values * size)];
                if (self.count == max_tensors) return error.TooMany;
                self.tensors[self.count] = t;
                self.count += 1;
                return .{ .tensor = @intCast(self.count - 1) };
            },
        }
    }
    fn rateOf(v: Value) u32 {
        switch (v) {
            .int => |x| return std.math.cast(u32, x) orelse 0,
            .text => |x| {
                const short_form = std.mem.endsWith(u8, x, "k");
                const whole = std.fmt.parseInt(u32, if (short_form) x[0 .. x.len - 1] else x, 10) catch return 0;
                return if (short_form) std.math.mul(u32, whole, 1000) catch 0 else whole;
            },
            else => return 0,
        }
    }
    fn named(self: *File, key: Value, v: Value) Error!void {
        if (v != .tensor) {
            if (key == .text and std.mem.eql(u8, key.text, "sr")) self.rate = rateOf(v);
            return;
        }
        if (key != .text or key.text.len == 0) return error.Refused;
        if (self.tensors[v.tensor].name.len != 0 or self.called(key.text) != null) return error.Refused;
        self.tensors[v.tensor].name = key.text;
    }
};

const Words = struct {
    b: []const u8,
    at: usize = 0,

    fn take(r: *Words, n: usize) Error![]const u8 {
        if (n > r.b.len - r.at) return error.NotTorch;
        defer r.at += n;
        return r.b[r.at..][0..n];
    }
    fn byte(r: *Words) Error!u8 {
        return (try r.take(1))[0];
    }
    fn line(r: *Words) Error![]const u8 {
        const rest = r.b[r.at..];
        const n = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, 256)], '\n') orelse return error.Refused;
        r.at += n + 1;
        return rest[0..n];
    }
};

const testing = std.testing;

/// A zip of stored parts, for the tests; checksums are not looked at.
const Zip = struct {
    buf: [4096]u8 = undefined,
    n: usize = 0,
    list: [1024]u8 = undefined,
    list_n: usize = 0,
    count: u16 = 0,

    fn put(b: []u8, n: *usize, s: []const u8) void {
        @memcpy(b[n.*..][0..s.len], s);
        n.* += s.len;
    }
    fn int(b: []u8, n: *usize, comptime T: type, x: T) void {
        std.mem.writeInt(T, b[n.*..][0..@sizeOf(T)], x, .little);
        n.* += @sizeOf(T);
    }
    fn add(z: *Zip, name: []const u8, data: []const u8) void {
        const at: u32 = @intCast(z.n);
        put(&z.buf, &z.n, "PK\x03\x04" ++ [_]u8{0} ** 14);
        int(&z.buf, &z.n, u32, @intCast(data.len));
        int(&z.buf, &z.n, u32, @intCast(data.len));
        int(&z.buf, &z.n, u16, @intCast(name.len));
        int(&z.buf, &z.n, u16, 0);
        put(&z.buf, &z.n, name);
        put(&z.buf, &z.n, data);
        put(&z.list, &z.list_n, "PK\x01\x02" ++ [_]u8{0} ** 16);
        int(&z.list, &z.list_n, u32, @intCast(data.len));
        int(&z.list, &z.list_n, u32, @intCast(data.len));
        int(&z.list, &z.list_n, u16, @intCast(name.len));
        put(&z.list, &z.list_n, &([_]u8{0} ** 12));
        int(&z.list, &z.list_n, u32, at);
        put(&z.list, &z.list_n, name);
        z.count += 1;
    }
    fn finish(z: *Zip) []u8 {
        const at: u32 = @intCast(z.n);
        put(&z.buf, &z.n, z.list[0..z.list_n]);
        put(&z.buf, &z.n, "PK\x05\x06" ++ [_]u8{0} ** 4);
        int(&z.buf, &z.n, u16, z.count);
        int(&z.buf, &z.n, u16, z.count);
        int(&z.buf, &z.n, u32, @intCast(z.list_n));
        int(&z.buf, &z.n, u32, at);
        int(&z.buf, &z.n, u16, 0);
        return z.buf[0..z.n];
    }
};

/// {"state_dict": OrderedDict([("a.b", three numbers from the second on)])}
/// as torch.save writes it, protocol 2.
const small = "\x80\x02}q\x00X\x0a\x00\x00\x00state_dictq\x01ccollections\nOrderedDict\nq\x02)Rq\x03" ++
    "X\x03\x00\x00\x00a.bq\x04ctorch._utils\n_rebuild_tensor_v2\nq\x05((X\x07\x00\x00\x00storageq\x06" ++
    "ctorch\nFloatStorage\nq\x07X\x01\x00\x00\x000q\x08X\x03\x00\x00\x00cpuq\x09K\x04tq\x0aQ" ++
    "K\x01K\x03K\x01\x86q\x0bK\x01K\x01\x86q\x0c\x89h\x02)Rq\x0dtq\x0eRq\x0fss.";

const Test = struct {
    var file: File = undefined;
    fn open(bytes: []const u8) Error!void {
        return file.open(bytes);
    }
};

test "pth: a table of tensors is read" {
    var z: Zip = .{};
    z.add("x/data.pkl", small);
    z.add("x/byteorder", "little");
    z.add("x/data/0", std.mem.asBytes(&[4]f32{ 1, 2, 3, 4.5 }));
    try Test.open(z.finish());
    const t = Test.file.find("a.b").?;
    try testing.expect(t.kind == .f32 and t.dims == 2 and t.shape[0] == 3 and t.shape[1] == 1 and t.values == 3);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&[3]f32{ 2, 3, 4.5 }), t.bytes);
    try testing.expect(Test.file.find("state_dict") == null);
}

/// torch.save(tensor): nothing around it, and no name.
const alone = "\x80\x02ctorch._utils\n_rebuild_tensor_v2\n((X\x07\x00\x00\x00storage" ++
    "ctorch\nFloatStorage\nX\x01\x00\x00\x000X\x03\x00\x00\x00cpuK\x04tQ" ++
    "K\x00K\x02K\x02\x86K\x02K\x01\x86\x89ccollections\nOrderedDict\n)RtR.";
test "pth: a file that is one tensor" {
    var z: Zip = .{};
    z.add("x/data.pkl", alone);
    z.add("x/data/0", std.mem.asBytes(&[4]f32{ 1, 2, 3, 4.5 }));
    try Test.open(z.finish());
    const t = Test.file.find("").?;
    try testing.expect(t.dims == 2 and t.shape[0] == 2 and t.shape[1] == 2 and t.values == 4);
}

test "pth: a table that lies columns first is only given when it is asked for as such" {
    var words: [alone.len]u8 = alone.*;
    const steps = std.mem.indexOf(u8, &words, "K\x02K\x01\x86").?;
    words[steps + 1] = 1;
    words[steps + 3] = 2;
    var z: Zip = .{};
    z.add("x/data.pkl", &words);
    z.add("x/data/0", std.mem.asBytes(&[4]f32{ 1, 2, 3, 4.5 }));
    try Test.open(z.finish());
    try testing.expect(Test.file.find("") == null);
    try testing.expect(Test.file.findTurned("").?.values == 4);
    // Steps that fit neither way.
    words[steps + 3] = 1;
    var y: Zip = .{};
    y.add("x/data.pkl", &words);
    y.add("x/data/0", std.mem.asBytes(&[4]f32{ 1, 2, 3, 4.5 }));
    try testing.expectError(error.Refused, Test.open(y.finish()));
}

test "pth: programs and broken files are refused" {
    // What a harmful file does: calls a function of the system.
    var z: Zip = .{};
    z.add("x/data.pkl", "\x80\x02cos\nsystem\nq\x00X\x04\x00\x00\x00calcq\x01\x85q\x02Rq\x03.");
    try testing.expectError(error.Refused, Test.open(z.finish()));
    // More numbers than the part has.
    var y: Zip = .{};
    y.add("x/data.pkl", small);
    y.add("x/data/0", std.mem.asBytes(&[3]f32{ 1, 2, 3 }));
    try testing.expectError(error.NotTorch, Test.open(y.finish()));
    // The part is not there.
    var w: Zip = .{};
    w.add("x/data.pkl", small);
    try testing.expectError(error.NotTorch, Test.open(w.finish()));
    try testing.expectError(error.NotTorch, Test.open(""));
    try testing.expectError(error.NotTorch, Test.open(&(@as([400]u8, @splat('P')))));
    // Any byte changed, any length: an error or a table, never a fault.
    var g: Zip = .{};
    g.add("x/data.pkl", small);
    g.add("x/data/0", std.mem.asBytes(&[4]f32{ 1, 2, 3, 4 }));
    const good = g.finish();
    var bad: [4096]u8 = undefined;
    for (0..good.len) |i| for ([_]u8{ 0x00, 0x01, 0x7f, 0x80, 0xff }) |x| {
        @memcpy(bad[0..good.len], good);
        bad[i] ^= x;
        Test.open(bad[0..good.len]) catch {};
    };
    for (0..good.len) |n| Test.open(good[0..n]) catch {};
}

test "sound: the rate that a voice's file names" {
    try testing.expectEqual(@as(u32, 48_000), File.rateOf(.{ .text = "48k" }));
    try testing.expectEqual(@as(u32, 40_000), File.rateOf(.{ .int = 40_000 }));
    try testing.expectEqual(@as(u32, 32_000), File.rateOf(.{ .text = "32000" }));
    for ([_]Value{ .nothing, .{ .int = -1 }, .{ .text = "k" }, .{ .text = "9999999k" } }) |x| try testing.expectEqual(@as(u32, 0), File.rateOf(x));
}
