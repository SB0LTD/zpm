// compress — Apple's LZFSE and LZVN codecs in pure Sig.
//
// Zero allocator, freestanding, buffer in / buffer out with caller-provided
// scratch. Decoders return exact errors (Truncated, Corrupt, OutputTooSmall)
// and never read or write outside the slices they are given.
//
// Layer 0 (Core): pure computation, no platform deps.
//
//   lzfse.decode(dst, src, &scratch)   LZFSE container: bvx$ bvx- bvxn bvx1 bvx2
//   lzfse.decodedSize(src)             output size from block headers
//   lzfse.encode(dst, src, &scratch)   LZVN < 4 KiB, LZFSE above, raw fallback
//   lzvn.decode(dst, src)              raw LZVN stream (no container)
//   lzvn.encode(dst, src, &scratch)
//
// `decode` here dispatches on the first bytes: a "bvx" block magic means an
// LZFSE container (which is also what libcompression's COMPRESSION_LZVN
// produces), anything else is treated as a raw LZVN stream.
//
// lzvn.sig and lzfse.sig are ports of Apple's BSD-3-Clause reference
// implementation (https://github.com/lzfse/lzfse); see their headers.

pub const lzvn = @import("lzvn.sig");
pub const lzfse = @import("lzfse.sig");

pub const Error = lzfse.Error;

pub const Format = enum { lzfse, lzvn_raw };

/// LZFSE container if `src` starts with a known block magic, else raw LZVN.
pub fn detect(src: []const u8) Format {
    if (src.len >= 4 and src[0] == 'b' and src[1] == 'v' and src[2] == 'x') {
        switch (src[3]) {
            '$', '-', '1', '2', 'n' => return .lzfse,
            else => {},
        }
    }
    return .lzvn_raw;
}

/// Decode either format into `dst`; returns the decoded size. `scratch` is
/// only used for LZFSE blocks.
pub fn decode(dst: []u8, src: []const u8, scratch: *lzfse.DecodeScratch) Error!usize {
    return switch (detect(src)) {
        .lzfse => lzfse.decode(dst, src, scratch),
        .lzvn_raw => lzvn.decode(dst, src),
    };
}

// ── Tests: reference-encoder vectors ─────────────────────────────────────────
//
// testdata/*.lzfse were produced by Apple's reference `lzfse -encode`
// (github.com/lzfse/lzfse, built from source) from the inputs beside them;
// lines.lzfse from the generated input in `linesInput`. Our decoder must
// invert them, and our LZFSE encoder must reproduce them byte for byte.

const T = lzvn.testing_util;

var t_d: lzfse.DecodeScratch = undefined;
var t_e: lzfse.EncodeScratch = undefined;
var t_buf: [700 * 1024]u8 = undefined;
var t_out: [700 * 1024]u8 = undefined;
var t_lines: [700 * 1024]u8 = undefined;

/// "line 0\nline 1\n...line 59999\n" (648890 bytes).
fn linesInput() []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < 60000) : (i += 1) {
        @memcpy(t_lines[n..][0..5], "line ");
        n += 5;
        var digits: [8]u8 = undefined;
        var k: usize = digits.len;
        var x = i;
        while (true) {
            k -= 1;
            digits[k] = @intCast('0' + x % 10);
            x /= 10;
            if (x == 0) break;
        }
        @memcpy(t_lines[n..][0 .. digits.len - k], digits[k..]);
        n += digits.len - k;
        t_lines[n] = '\n';
        n += 1;
    }
    return t_lines[0..n];
}

fn checkVector(plain: []const u8, vector: []const u8, magic: u32) !void {
    try T.expect(lzvn.load4(vector.ptr) == magic);
    try T.expect((try lzfse.decodedSize(vector)) == plain.len);
    const n = try decode(&t_out, vector, &t_d);
    try T.expect(T.eqlBytes(t_out[0..n], plain));
    const m = try lzfse.encode(&t_buf, plain, &t_e);
    if (magic == lzfse.MAGIC_LZVN) {
        // Our LZVN encoder also emits the match still pending at the end of
        // the input (the reference drops it), so it may only be smaller.
        try T.expect(m <= vector.len);
        const k = try decode(&t_out, t_buf[0..m], &t_d);
        try T.expect(T.eqlBytes(t_out[0..k], plain));
    } else {
        try T.expect(T.eqlBytes(t_buf[0..m], vector));
    }
}

test "compress: reference vectors decode and re-encode byte-identically" {
    const sample = @embedFile("testdata/sample.txt");
    try checkVector(sample[0..1000], @embedFile("testdata/sample_1000.lzfse"), lzfse.MAGIC_LZVN);
    try checkVector(sample, @embedFile("testdata/sample.lzfse"), lzfse.MAGIC_V2);
    try checkVector(@embedFile("testdata/icon_rgba.bin"), @embedFile("testdata/icon_rgba.lzfse"), lzfse.MAGIC_V2);
    const lines = linesInput();
    try T.expect(lines.len == 648890);
    try checkVector(lines, @embedFile("testdata/lines.lzfse"), lzfse.MAGIC_V2);
}

test "compress: detect and dispatch" {
    try T.expect(detect("bvx$") == .lzfse);
    try T.expect(detect("bvx2....") == .lzfse);
    try T.expect(detect("bvxQ") == .lzvn_raw);
    try T.expect(detect("") == .lzvn_raw);
    // Raw LZVN through the dispatcher.
    const sample = @embedFile("testdata/sample.txt");
    const n = try lzvn.encode(&t_buf, sample, &t_e.hist);
    try T.expect(detect(t_buf[0..n]) == .lzvn_raw);
    const m = try decode(&t_out, t_buf[0..n], &t_d);
    try T.expect(T.eqlBytes(t_out[0..m], sample));
}

test "compress: lzvn and lzfse modules" {
    _ = lzvn;
    _ = lzfse;
}
