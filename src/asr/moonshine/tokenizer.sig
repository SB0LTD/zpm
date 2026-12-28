//! Token numbers to text, for the byte-fallback BPE vocabulary the Moonshine
//! models share. Reads the published tokenizer.json, or the smaller
//! tokenizer.bin of the Moonshine Voice releases, in place.
const Dialect = enum { json, bin };

/// Ordinary tokens; the numbers above are control tokens without text.
pub const vocabulary = 32000;
/// Unknown, begin and end.
const specials = 3;
const longest = 255;
/// U+2581 stands for a space.
const space = "\xe2\x96\x81";

pub const Error = error{ BadTokenizer, OutputTooSmall };

/// Caller storage: where each token's text lies in the file.
pub const Index = struct {
    offsets: [vocabulary]u32 = undefined,
    lengths: [vocabulary]u8 = undefined,
};

pub const Tokenizer = struct {
    file: []const u8,
    index: *const Index,
    dialect: Dialect,

    /// `file` and `index` must outlive the tokenizer.
    pub fn init(file: []const u8, index: *Index) Error!Tokenizer {
        if (file.len == 0 or file.len > 0xffff_ffff) return error.BadTokenizer;
        if (file[0] == '{') try indexJson(file, index) else try indexBin(file, index);
        const self = Tokenizer{ .file = file, .index = index, .dialect = if (file[0] == '{') .json else .bin };
        // The fixed part of the vocabulary shows it is the right kind of file.
        if (!same(self.raw(0), "<unk>") or !same(self.raw(1), "<s>") or !same(self.raw(2), "</s>")) return error.BadTokenizer;
        return self;
    }

    fn raw(self: *const Tokenizer, token: usize) []const u8 {
        return self.file[self.index.offsets[token]..][0..self.index.lengths[token]];
    }

    /// UTF-8 text of the tokens, without the leading space. Bytes that form no
    /// valid character become U+FFFD, as in the reference decoder.
    pub fn decode(self: *const Tokenizer, tokens: []const u32, output: []u8) Error![]const u8 {
        var out = Out{ .bytes = output };
        for (tokens) |token| {
            if (token < specials or token >= vocabulary) continue;
            const piece = self.raw(token);
            if (byteToken(piece)) |byte| {
                try out.put(byte);
                continue;
            }
            try out.settle();
            var i: usize = 0;
            while (i < piece.len) {
                if (piece.len - i >= 3 and same(piece[i..][0..3], space)) {
                    try out.put(' ');
                    i += 3;
                } else if (self.dialect == .json and piece[i] == '\\') {
                    const from = out.len;
                    i += try escape(piece[i..], &out);
                    if (same(out.bytes[from..out.len], space)) {
                        out.len = from;
                        try out.put(' ');
                    }
                } else {
                    try out.put(piece[i]);
                    i += 1;
                }
            }
            out.settled = out.len;
        }
        try out.settle();
        const text = out.bytes[0..out.len];
        return if (text.len > 0 and text[0] == ' ') text[1..] else text;
    }

    const Out = struct {
        bytes: []u8,
        len: usize = 0,
        /// Bytes before this are whole characters; after it, a byte token run.
        settled: usize = 0,

        fn put(self: *Out, byte: u8) Error!void {
            if (self.len == self.bytes.len) return error.OutputTooSmall;
            self.bytes[self.len] = byte;
            self.len += 1;
        }
        /// Closes a run of byte tokens: valid UTF-8 stays, else one U+FFFD each.
        fn settle(self: *Out) Error!void {
            const run = self.bytes[self.settled..self.len];
            if (!validUtf8(run)) {
                const count = run.len;
                self.len = self.settled;
                for (0..count) |_| for ("\xef\xbf\xbd") |byte| try self.put(byte);
            }
            self.settled = self.len;
        }
    };
};

/// The value of a token spelled <0xNN>.
fn byteToken(piece: []const u8) ?u8 {
    if (piece.len != 6 or !same(piece[0..3], "<0x") or piece[5] != '>') return null;
    const high = hex(piece[3]) orelse return null;
    const low = hex(piece[4]) orelse return null;
    return high * 16 + low;
}
fn hex(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// One JSON escape; returns its length in the file.
fn escape(text: []const u8, out: *Tokenizer.Out) Error!usize {
    if (text.len < 2) return error.BadTokenizer;
    const simple: u8 = switch (text[1]) {
        '"', '\\', '/' => text[1],
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        'b' => 8,
        'f' => 12,
        'u' => {
            const first = try unit(text);
            var code: u32 = first;
            var used: usize = 6;
            if (first >= 0xd800 and first < 0xdc00) {
                const second = try unit(text[6..]);
                if (second < 0xdc00 or second > 0xdfff) return error.BadTokenizer;
                code = 0x10000 + ((@as(u32, first) - 0xd800) << 10) + (second - 0xdc00);
                used = 12;
            } else if (first >= 0xdc00 and first < 0xe000) return error.BadTokenizer;
            if (code < 0x80) {
                try out.put(@intCast(code));
            } else if (code < 0x800) {
                try out.put(@intCast(0xc0 | (code >> 6)));
                try out.put(@intCast(0x80 | (code & 63)));
            } else if (code < 0x10000) {
                try out.put(@intCast(0xe0 | (code >> 12)));
                try out.put(@intCast(0x80 | ((code >> 6) & 63)));
                try out.put(@intCast(0x80 | (code & 63)));
            } else {
                try out.put(@intCast(0xf0 | (code >> 18)));
                try out.put(@intCast(0x80 | ((code >> 12) & 63)));
                try out.put(@intCast(0x80 | ((code >> 6) & 63)));
                try out.put(@intCast(0x80 | (code & 63)));
            }
            return used;
        },
        else => return error.BadTokenizer,
    };
    try out.put(simple);
    return 2;
}
fn unit(text: []const u8) Error!u16 {
    if (text.len < 6 or text[0] != '\\' or text[1] != 'u') return error.BadTokenizer;
    var value: u16 = 0;
    for (text[2..6]) |c| value = (value << 4) | (hex(c) orelse return error.BadTokenizer);
    return value;
}

fn validUtf8(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        const n: usize = if (c < 0x80) 1 else if (c >= 0xc2 and c < 0xe0) 2 else if (c >= 0xe0 and c < 0xf0) 3 else if (c >= 0xf0 and c < 0xf5) 4 else return false;
        if (n > text.len - i) return false;
        for (text[i + 1 ..][0 .. n - 1]) |next| if (next & 0xc0 != 0x80) return false;
        // Overlong forms, surrogates and values past U+10FFFF.
        if (n == 3 and ((c == 0xe0 and text[i + 1] < 0xa0) or (c == 0xed and text[i + 1] > 0x9f))) return false;
        if (n == 4 and ((c == 0xf0 and text[i + 1] < 0x90) or (c == 0xf4 and text[i + 1] > 0x8f))) return false;
        i += n;
    }
    return true;
}

/// Each token: its length (one byte, or two with the top bit set) and bytes.
fn indexBin(file: []const u8, index: *Index) Error!void {
    var at: usize = 0;
    for (&index.offsets, &index.lengths) |*offset, *length| {
        if (at == file.len) return error.BadTokenizer;
        var n: usize = file[at];
        at += 1;
        if (n >= 128) {
            if (at == file.len) return error.BadTokenizer;
            n = @as(usize, file[at]) * 128 + n - 128;
            at += 1;
        }
        if (n > longest or n > file.len - at) return error.BadTokenizer;
        offset.* = @intCast(at);
        length.* = @intCast(n);
        at += n;
    }
}

/// The "vocab" object of the "model" object: "text": number, ...
fn indexJson(file: []const u8, index: *Index) Error!void {
    const key = "\"vocab\"";
    var at: usize = 0;
    while (true) : (at += 1) {
        if (file.len - at < key.len) return error.BadTokenizer;
        if (file[at] == '"' and same(file[at..][0..key.len], key)) break;
    }
    var json = Json{ .file = file, .at = at + key.len };
    try json.expect(':');
    try json.expect('{');
    @memset(&index.offsets, 0);
    for (0..vocabulary) |i| {
        if (i > 0) try json.expect(',');
        try json.expect('"');
        const start = json.at;
        while (true) : (json.at += 1) {
            if (json.at >= file.len) return error.BadTokenizer;
            if (file[json.at] == '"') break;
            if (file[json.at] == '\\') json.at += 1;
        }
        const length = json.at - start;
        json.at += 1;
        if (length > longest) return error.BadTokenizer;
        try json.expect(':');
        const token = try json.number();
        // An offset of zero marks a token not seen yet; two alike leave a gap.
        if (token >= vocabulary or index.offsets[token] != 0) return error.BadTokenizer;
        index.offsets[token] = @intCast(start);
        index.lengths[token] = @intCast(length);
    }
}
const Json = struct {
    file: []const u8,
    at: usize,

    fn blank(self: *Json) void {
        while (self.at < self.file.len) : (self.at += 1) switch (self.file[self.at]) {
            ' ', '\t', '\r', '\n' => {},
            else => return,
        };
    }
    fn expect(self: *Json, c: u8) Error!void {
        self.blank();
        if (self.at >= self.file.len or self.file[self.at] != c) return error.BadTokenizer;
        self.at += 1;
    }
    fn number(self: *Json) Error!usize {
        self.blank();
        var value: usize = 0;
        const start = self.at;
        while (self.at < self.file.len and self.at - start < 7) : (self.at += 1) switch (self.file[self.at]) {
            '0'...'9' => |c| value = value * 10 + c - '0',
            else => break,
        };
        if (self.at == start) return error.BadTokenizer;
        return value;
    }
};

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
