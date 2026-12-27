// Tests of the TLS 1.2 side of the client: numbers and whole connections made
// by other implementations (testvec_tls12.sig), and a small server that can be
// told to do one thing wrong.
// Layer 1: crypto tests (internal to the tls_client directory module).

const std = @import("std");
const sha256 = @import("sha256");
const p256 = @import("p256");
const x25519 = @import("x25519");
const sha512 = @import("sha512.sig");
const records = @import("record.sig");
const x509 = @import("x509.sig");
const tls = @import("tls.sig");
const tls12 = @import("tls12.sig");
const vec = @import("testvec_tls12.sig");
const pki = @import("testvec_pki.sig");
const testing = std.testing;

const site = "tls.galaxy.test";
const today: i64 = 1790812800; // 2026-10-01, inside both test authorities' time
const entropy = [_]u8{0x42} ** 32 ++ [_]u8{0x24} ** 32;

fn unhex(out: []u8, digits: []const u8) []u8 {
    return std.fmt.hexToBytes(out, digits) catch unreachable;
}
fn isHex(digits: []const u8, bytes: []const u8) !void {
    var buf: [8192]u8 = undefined;
    try testing.expectEqualSlices(u8, unhex(&buf, digits), bytes);
}

// ── Numbers from elsewhere ──────────────────────────────────────────────

test "tls12: the pseudorandom function" {
    var secret: [48]u8 = undefined;
    var seed: [64]u8 = undefined;
    for (&secret, 0..) |*b, i| b.* = @intCast(0x10 + i);
    for (&seed, 0..) |*b, i| b.* = @intCast(0x80 + i);
    var out: [100]u8 = undefined;
    tls12.prf(.sha256, &secret, "test label", &seed, &out);
    try isHex(vec.prf_sha256, &out);
    tls12.prf(.sha384, &secret, "test label", &seed, &out);
    try isHex(vec.prf_sha384, &out);
    // A shorter output is the beginning of a longer one.
    tls12.prf(.sha256, &secret, "test label", &seed, out[0..12]);
    try isHex(vec.prf_sha256[0..24], out[0..12]);
}

test "tls12: records of the three ciphers" {
    var master: [48]u8 = undefined;
    for (&master, 0..) |*b, i| b.* = @intCast(0x10 + i);
    const ours: [32]u8 = @splat(1);
    const theirs: [32]u8 = @splat(2);
    for (vec.sealed) |v| {
        var pair = tls12.keyPair(tls12.byId(v.suite).?.suite, &master, &ours, &theirs);
        var reader = pair.client;
        const at = tls12.contentAt(pair.client.aead);
        for ([_][]const u8{ v.first, v.second }) |want| {
            var buf: [64]u8 = undefined;
            @memcpy(buf[at..][0..8], "a record");
            const rec = try tls12.sealRecord(&pair.client, &buf, 23, 8);
            try isHex(want, rec);
            const got = try tls12.openRecord(&reader, buf[0..rec.len]);
            try testing.expectEqual(@as(u8, 23), got.content_type);
            try testing.expectEqualStrings("a record", got.content);
        }
        // Another place in the row, another type, a changed byte, a cut end.
        var buf: [64]u8 = undefined;
        var again = tls12.keyPair(tls12.byId(v.suite).?.suite, &master, &ours, &theirs).client;
        again.seq = 1;
        try testing.expectError(error.DecryptFailed, tls12.openRecord(&again, unhex(&buf, v.first)));
        again.seq = 0;
        const typed = unhex(&buf, v.first);
        typed[0] = 22;
        try testing.expectError(error.DecryptFailed, tls12.openRecord(&again, typed));
        const changed = unhex(&buf, v.first);
        changed[at + 1] ^= 1;
        try testing.expectError(error.DecryptFailed, tls12.openRecord(&again, changed));
        const whole = unhex(&buf, v.first);
        try testing.expectError(error.BadRecord, tls12.openRecord(&again, whole[0 .. whole.len - 1]));
        try testing.expectEqualStrings("a record", (try tls12.openRecord(&again, unhex(&buf, v.first))).content);
    }
}

test "tls12: RSA signatures, PSS and PKCS#1, with every hash" {
    var der: [1024]u8 = undefined;
    const leaf = try x509.parse(unhex(&der, vec.rsa_der));
    for (vec.signatures) |v| {
        var buf: [512]u8 = undefined;
        const sig = unhex(&buf, v.sig);
        try tls12.verifySigned(&leaf, .rsa, v.scheme, vec.signed_text, sig);
        try testing.expectError(error.Invalid, tls12.verifySigned(&leaf, .rsa, v.scheme, "something else", sig));
        try testing.expectError(error.Unsupported, tls12.verifySigned(&leaf, .ecdsa, v.scheme, vec.signed_text, sig));
        sig[100] ^= 4;
        try testing.expectError(error.Invalid, tls12.verifySigned(&leaf, .rsa, v.scheme, vec.signed_text, sig));
    }
    // SHA-1 is not known, with either kind of key.
    try testing.expectError(error.Unsupported, tls12.verifySigned(&leaf, .rsa, 0x0201, vec.signed_text, ""));
    try testing.expectError(error.Unsupported, tls12.verifySigned(&leaf, .ecdsa, 0x0203, vec.signed_text, ""));
}

/// What a socket would be: bytes to read, and what was written.
const Pipe = struct {
    in: []const u8,
    at: usize = 0,
    out: [512]u8 = undefined,
    out_len: usize = 0,

    fn transport(self: *Pipe) tls.Transport {
        return .{ .ctx = self, .readFn = readFn, .writeFn = writeFn };
    }
    fn readFn(ctx: *anyopaque, buf: []u8) tls.Error!usize {
        const self: *Pipe = @ptrCast(@alignCast(ctx));
        const n = @min(buf.len, self.in.len - self.at);
        @memcpy(buf[0..n], self.in[self.at..][0..n]);
        self.at += n;
        return n;
    }
    fn writeFn(ctx: *anyopaque, data: []const u8) tls.Error!void {
        const self: *Pipe = @ptrCast(@alignCast(ctx));
        @memcpy(self.out[self.out_len..][0..data.len], data);
        self.out_len += data.len;
    }
};

fn vecRoots(out: []x509.Cert) usize {
    const S = struct {
        var der: [512]u8 = undefined;
    };
    return tls.parseRootsDer(&.{unhex(&S.der, vec.root_der)}, out);
}

test "tls12: whole connections with OpenSSL's server, byte for byte" {
    const ask = "GET / HTTP/1.1\r\n\r\n";
    const reply = "HTTP/1.1 200 OK\r\n\r\nhello";
    for (vec.recorded) |v| {
        var client: tls.Client = undefined;
        try client.init(.{ .hostname = site, .now = today, .roots_fn = vecRoots, .tls12 = true }, &entropy);
        var out: [tls.Client.MAX_OUTPUT]u8 = undefined;
        var in: [8192]u8 = undefined;
        try isHex(v.hello, out[0..try client.start(&out)]);
        const flight = unhex(&in, v.flight);
        const one = try client.feed(flight, &out);
        try testing.expectEqual(flight.len, one.consumed);
        try isHex(v.answer, out[0..one.written]);
        try testing.expect(!client.done());
        const two = try client.feed(unhex(&in, v.finish), &out);
        try testing.expectEqual(@as(usize, 0), two.written);
        try testing.expect(client.done());
        try testing.expectEqual(@as(u16, 0x0303), client.version());
        try testing.expectEqual(v.suite, client.suiteId());
        try testing.expectEqual(v.group, client.group());
        try testing.expectEqualStrings("http/1.1", client.negotiatedAlpn());
        try testing.expect(client.peerCertificateCount() >= 1);
        try testing.expectEqual(@as(usize, 0), client.goodbye().len);

        // As a connection.
        const answer = unhex(&in, v.reply);
        var pipe: Pipe = .{ .in = answer };
        var conn = client.conn(pipe.transport());
        try conn.write(ask);
        try isHex(v.request, pipe.out[0..pipe.out_len]);
        var got: [64]u8 = undefined;
        // (in two pieces: what is left waits)
        try testing.expectEqual(@as(usize, 10), try conn.read(got[0..10]));
        try testing.expectEqual(reply.len - 10, conn.buffered());
        const rest = try conn.read(got[10..]);
        try testing.expectEqualStrings(reply, got[0 .. 10 + rest]);
        try testing.expectError(error.Closed, conn.read(&got));

        // Without the close_notify the end is not an end.
        const first = 5 + ((@as(usize, answer[3]) << 8) | answer[4]);
        var cut: Pipe = .{ .in = answer[0..first] };
        var short = client.conn(cut.transport());
        try testing.expectEqual(reply.len, try short.read(&got));
        try testing.expectError(error.Io, short.read(&got));

        // As a session over the caller's buffers.
        var s = client.session();
        var buf: [128]u8 = undefined;
        @memcpy(buf[tls.Session.header_bytes..][0..ask.len], ask);
        try isHex(v.request, try s.seal(&buf, ask.len));
        try testing.expectEqualStrings(reply, (try s.open(answer[0..first])).data);
        try testing.expect((try s.open(answer[first..])) == .close_notify);
        try testing.expect(s.peer_closed);
        try isHex(v.bye, try s.closeNotify(&buf));
        try testing.expectError(error.UnexpectedMessage, s.keyUpdate(&buf));
        s.wipe();
        client.wipe();
    }
}

// ── A server that errs ──────────────────────────────────────────────────

const Fault = enum {
    none,
    // allowed
    warns, // "unrecognized_name" before the ServerHello
    greets, // a HelloRequest in the middle
    // the ServerHello
    knows13,
    knows12,
    version11,
    cbc,
    compressed,
    foreign_extension,
    extension_twice,
    renegotiation,
    other_protocol,
    rsa_suite,
    // the rest of its flight
    alone, // the leaf without its issuer
    short_certificate,
    no_exchange,
    exchange_first,
    explicit_curve,
    wrong_group,
    off_curve,
    zero_point,
    bad_signature,
    sha1,
    rsa_scheme,
    short_exchange,
    asks_twice,
    long_done,
    early_change,
    after_done,
    // its last flight
    bad_finished,
    short_finished,
    no_change,
    change_twice,
    data_first,
    after_finished,
    broken_tag,
};

const Setup = struct {
    suite: u16 = 0xC02B,
    group: u16 = 0x001D,
    extended: bool = true,
    asks: bool = false,
    /// 0: a record for each message. Otherwise records of this many bytes,
    /// wherever messages begin or end.
    cut: usize = 0,
    fault: Fault = .none,
};

const Server = struct {
    setup: Setup,
    out: [16384]u8 = undefined,
    out_len: usize = 0,
    /// Every handshake message so far.
    log: [8192]u8 = undefined,
    log_len: usize = 0,
    /// Messages of the flight being made.
    pending: [8192]u8 = undefined,
    pending_len: usize = 0,
    client_random: [32]u8 = undefined,
    random: [32]u8 = [_]u8{0xA5} ** 32,
    master: [48]u8 = undefined,
    pair: tls12.Pair = undefined,

    const scalar = [_]u8{0x58} ++ [_]u8{0x5A} ** 31; // (good for both groups)

    fn sent(self: *Server) []const u8 {
        defer self.out_len = 0;
        return self.out[0..self.out_len];
    }
    fn emit(self: *Server, bytes: []const u8) void {
        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        self.out_len += bytes.len;
    }
    fn plain(self: *Server, kind: u8, bytes: []const u8) void {
        self.emit(&.{ kind, 3, 3, @intCast(bytes.len >> 8), @truncate(bytes.len) });
        self.emit(bytes);
    }
    fn keep(self: *Server, bytes: []const u8) void {
        @memcpy(self.log[self.log_len..][0..bytes.len], bytes);
        self.log_len += bytes.len;
    }
    fn message(self: *Server, kind: u8, body: []const u8) void {
        const head = [4]u8{ kind, 0, @intCast(body.len >> 8), @truncate(body.len) };
        for ([_][]const u8{ &head, body }) |b| {
            @memcpy(self.pending[self.pending_len..][0..b.len], b);
            self.pending_len += b.len;
            if (kind != 0) self.keep(b);
        }
    }
    fn ship(self: *Server) void {
        var rest: []const u8 = self.pending[0..self.pending_len];
        while (rest.len != 0) {
            const n = if (self.setup.cut != 0) @min(self.setup.cut, rest.len) else 4 + ((@as(usize, rest[2]) << 8) | rest[3]);
            self.plain(22, rest[0..n]);
            rest = rest[n..];
        }
        self.pending_len = 0;
    }
    fn hash(self: *const Server) records.HashId {
        return tls12.byId(self.setup.suite).?.suite.hash;
    }
    fn digestOfLog(self: *const Server, out: *[48]u8) []const u8 {
        const all = self.log[0..self.log_len];
        if (self.hash() == .sha384) {
            out.* = sha512.sha384(all);
            return out;
        }
        out[0..32].* = sha256.hash(all);
        return out[0..32];
    }

    /// The answer to a ClientHello record.
    fn greet(self: *Server, hello: []const u8) void {
        const f = self.setup.fault;
        self.keep(hello[5..]);
        self.client_random = hello[11..43].*;
        if (f == .warns) self.plain(21, &.{ 1, 112 });
        if (f == .knows13) self.random[24..32].* = "DOWNGRD\x01".*;
        if (f == .knows12) self.random[24..32].* = "DOWNGRD\x00".*;

        var b: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&b);
        w.writeAll(&.{ 3, if (f == .version11) 2 else 3 }) catch unreachable;
        w.writeAll(&self.random) catch unreachable;
        w.writeAll(&.{ 2, 0xAB, 0xCD }) catch unreachable; // a session of its own
        w.writeInt(u16, switch (f) {
            .cbc => 0xC023,
            .rsa_suite => 0xC02F,
            else => self.setup.suite,
        }, .big) catch unreachable;
        w.writeByte(if (f == .compressed) 1 else 0) catch unreachable;
        var e: [128]u8 = undefined;
        var x: std.Io.Writer = .fixed(&e);
        if (self.setup.extended) x.writeAll(&.{ 0, 23, 0, 0 }) catch unreachable;
        if (f == .extension_twice) x.writeAll(&.{ 0, 23, 0, 0 }) catch unreachable;
        x.writeAll(&.{ 0, 11, 0, 4, 3, 0, 1, 2 }) catch unreachable;
        x.writeAll(if (f == .renegotiation) &.{ 0xFF, 1, 0, 2, 1, 9 } else &.{ 0xFF, 1, 0, 1, 0 }) catch unreachable;
        if (f == .foreign_extension) x.writeAll(&.{ 0, 35, 0, 0 }) catch unreachable;
        if (f == .other_protocol) x.writeAll(&.{ 0, 16, 0, 5, 0, 3, 2, 'h', '2' }) catch unreachable;
        w.writeInt(u16, @intCast(x.buffered().len), .big) catch unreachable;
        w.writeAll(x.buffered()) catch unreachable;
        self.message(2, w.buffered());

        if (f == .exchange_first) self.exchange();
        self.certificate();
        if (f == .greets) self.message(0, "");
        if (f != .no_exchange and f != .exchange_first) self.exchange();
        const request = [_]u8{ 1, 64, 0, 2, 4, 3, 0, 0 };
        if (self.setup.asks) self.message(13, &request);
        if (f == .asks_twice) for (0..2) |_| self.message(13, &request);
        if (f == .early_change) {
            self.ship();
            self.plain(20, &.{1});
        }
        self.message(14, if (f == .long_done) "x" else "");
        if (f == .after_done) {
            // (in one record with the ServerHelloDone)
            self.message(14, "");
            self.setup.cut = 4096;
        }
        self.ship();
    }

    fn certificate(self: *Server) void {
        var b: [2048]u8 = undefined;
        var n: usize = 3;
        const chain: []const []const u8 = &.{ &pki.leaf_der, &pki.inter_der };
        for (chain[0..if (self.setup.fault == .alone) 1 else 2]) |der| {
            b[n..][0..3].* = .{ 0, @intCast(der.len >> 8), @truncate(der.len) };
            @memcpy(b[n + 3 ..][0..der.len], der);
            n += 3 + der.len;
        }
        const len = n - 3 - @intFromBool(self.setup.fault == .short_certificate);
        b[0..3].* = .{ 0, @intCast(len >> 8), @truncate(len) };
        self.message(11, b[0..n]);
    }

    fn exchange(self: *Server) void {
        const f = self.setup.fault;
        const on_p256 = self.setup.group == 0x0017;
        const len: usize = if (on_p256) 65 else 32;
        // The two randoms, then what is sent.
        var b: [256]u8 = undefined;
        b[0..32].* = self.client_random;
        b[32..64].* = self.random;
        b[64..68].* = .{ if (f == .explicit_curve) 1 else 3, 0, @truncate(self.setup.group), @intCast(len) };
        if (f == .wrong_group) b[66] = 0x18;
        if (on_p256) {
            if (!p256.ecdhKeypair(&scalar, b[68..133])) unreachable;
        } else b[68..100].* = x25519.publicKey(&scalar);
        if (f == .off_curve) b[132] ^= 1;
        if (f == .zero_point) b[68..100].* = @splat(0);
        const end = 68 + len;
        const digest = sha256.hash(b[0..end]);
        var raw: [64]u8 = undefined;
        if (!p256.sign(&pki.leaf_priv, &digest, &raw)) unreachable;
        if (f == .bad_signature) raw[40] ^= 1;
        b[end..][0..2].* = switch (f) {
            .sha1 => .{ 2, 3 },
            .rsa_scheme => .{ 8, 4 },
            else => .{ 4, 3 },
        };
        // SEQUENCE { INTEGER r, INTEGER s }
        var n = end + 6;
        for ([_][]const u8{ raw[0..32], raw[32..64] }) |half| {
            var h = half;
            while (h.len > 1 and h[0] == 0) h = h[1..];
            const pad: usize = h[0] >> 7;
            b[n] = 2;
            b[n + 1] = @intCast(h.len + pad);
            b[n + 2] = 0;
            @memcpy(b[n + 2 + pad ..][0..h.len], h);
            n += 2 + pad + h.len;
        }
        b[end + 2 ..][0..4].* = .{ 0, @intCast(n - end - 4), 0x30, @intCast(n - end - 6) };
        self.message(12, b[64 .. n - @intFromBool(f == .short_exchange)]);
    }

    /// Takes the client's flight, checks it, and gives the last answer.
    fn answer(self: *Server, flight: []const u8) !void {
        const f = self.setup.fault;
        var rest = flight;
        if (self.setup.asks) {
            const none = [_]u8{ 22, 3, 3, 0, 7, 11, 0, 0, 3, 0, 0, 0 };
            try testing.expectEqualSlices(u8, &none, rest[0..none.len]);
            self.keep(rest[5..none.len]);
            rest = rest[none.len..];
        }
        const on_p256 = self.setup.group == 0x0017;
        const len: usize = if (on_p256) 65 else 32;
        try testing.expectEqualSlices(u8, &.{ 22, 3, 3, 0, @intCast(5 + len), 16, 0, 0, @intCast(1 + len), @intCast(len) }, rest[0..10]);
        var shared: [32]u8 = undefined;
        if (on_p256) {
            if (!p256.ecdhShared(&scalar, rest[10..75], &shared)) return error.TestUnexpectedResult;
        } else shared = x25519.sharedSecret(&scalar, rest[10..42]);
        self.keep(rest[5 .. 10 + len]);
        rest = rest[10 + len ..];
        var th: [48]u8 = undefined;
        if (self.setup.extended) {
            tls12.prf(self.hash(), &shared, "extended master secret", self.digestOfLog(&th), &self.master);
        } else {
            const seed: [64]u8 = self.client_random ++ self.random;
            tls12.prf(self.hash(), &shared, "master secret", &seed, &self.master);
        }
        self.pair = tls12.keyPair(tls12.byId(self.setup.suite).?.suite, &self.master, &self.client_random, &self.random);

        try testing.expectEqualSlices(u8, &.{ 20, 3, 3, 0, 1, 1 }, rest[0..6]);
        var buf: [128]u8 = undefined;
        @memcpy(buf[0 .. rest.len - 6], rest[6..]);
        const got = try tls12.openRecord(&self.pair.client, buf[0 .. rest.len - 6]);
        var want = [_]u8{ 20, 0, 0, 12 } ++ [_]u8{0} ** 12;
        tls12.prf(self.hash(), &self.master, "client finished", self.digestOfLog(&th), want[4..16]);
        try testing.expectEqual(@as(u8, 22), got.content_type);
        try testing.expectEqualSlices(u8, &want, got.content);
        self.keep(&want);

        if (f != .no_change) self.plain(20, &.{1});
        if (f == .change_twice) self.plain(20, &.{1});
        if (f == .data_first) self.protect(23, "too early");
        tls12.prf(self.hash(), &self.master, "server finished", self.digestOfLog(&th), want[4..16]);
        if (f == .bad_finished) want[9] ^= 1;
        if (f == .short_finished) want[3] = 11;
        const more = [_]u8{ 14, 0, 0, 0 };
        const both = want ++ more;
        self.protect(22, switch (f) {
            .short_finished => want[0..15],
            .after_finished => &both,
            else => &want,
        });
        if (f == .broken_tag) self.out[self.out_len - 1] ^= 1;
    }

    fn protect(self: *Server, kind: u8, content: []const u8) void {
        var buf: [256]u8 = undefined;
        @memcpy(buf[tls12.contentAt(self.pair.server.aead)..][0..content.len], content);
        self.emit(tls12.sealRecord(&self.pair.server, &buf, kind, content.len) catch unreachable);
    }

    /// The description in the client's last alert.
    fn alertOf(self: *Server, record: []const u8) !u8 {
        var buf: [64]u8 = undefined;
        @memcpy(buf[0..record.len], record);
        try testing.expectEqual(@as(u8, 21), record[0]);
        const content: []const u8 = if (record.len == 7) buf[5..7] else (try tls12.openRecord(&self.pair.client, buf[0..record.len])).content;
        try testing.expectEqual(@as(usize, 2), content.len);
        try testing.expectEqual(@as(u8, 2), content[0]); // fatal
        return content[1];
    }
};

fn pkiRoots(out: []x509.Cert) usize {
    return tls.parseRootsDer(&.{&pki.root_der}, out);
}

const usual: tls.ClientOptions = .{ .hostname = site, .now = today, .roots_fn = pkiRoots, .tls12 = true };

fn connect(client: *tls.Client, server: *Server, opts: tls.ClientOptions) !void {
    try client.init(opts, &entropy);
    var out: [tls.Client.MAX_OUTPUT]u8 = undefined;
    server.greet(out[0..try client.start(&out)]);
    const one = try client.feed(server.sent(), &out);
    try testing.expect(one.written != 0);
    try server.answer(out[0..one.written]);
    _ = try client.feed(server.sent(), &out);
    try testing.expect(client.done());
}

test "tls12: every suite, group and way of cutting the messages" {
    for ([_]Setup{
        .{},
        .{ .suite = 0xC02C },
        .{ .suite = 0xCCA9 },
        .{ .group = 0x0017 },
        .{ .suite = 0xC02C, .group = 0x0017, .extended = false },
        .{ .extended = false },
        .{ .asks = true },
        .{ .cut = 1 },
        .{ .cut = 7, .asks = true },
        .{ .cut = 300 },
        .{ .cut = 8192 },
        .{ .fault = .warns },
        .{ .fault = .greets },
        .{ .fault = .greets, .cut = 5 },
    }) |setup| {
        var server: Server = .{ .setup = setup };
        var client: tls.Client = undefined;
        try connect(&client, &server, usual);
        try testing.expectEqual(setup.suite, client.suiteId());
        try testing.expectEqual(setup.group, client.group());
        try testing.expectEqual(@as(usize, 2), client.peerCertificateCount());
        try testing.expectEqualSlices(u8, &pki.leaf_der, client.peerCertificate(0).?);
        try testing.expectEqualSlices(u8, &pki.inter_der, client.peerCertificate(1).?);
        client.wipe();
    }
}

test "tls12: each wrong step is refused, and the server is told" {
    const Case = struct { Fault, tls.Error, u8 };
    for ([_]Case{
        .{ .knows13, error.HandshakeFailed, 47 },
        .{ .knows12, error.HandshakeFailed, 47 },
        .{ .version11, error.UnsupportedParams, 70 },
        .{ .cbc, error.UnsupportedParams, 47 },
        .{ .compressed, error.UnsupportedParams, 47 },
        .{ .foreign_extension, error.UnsupportedParams, 110 },
        .{ .extension_twice, error.HandshakeFailed, 47 },
        .{ .renegotiation, error.HandshakeFailed, 40 },
        .{ .other_protocol, error.HandshakeFailed, 47 },
        .{ .rsa_suite, error.CertInvalid, 42 },
        .{ .alone, error.CertInvalid, 48 },
        .{ .short_certificate, error.BadRecord, 50 },
        .{ .no_exchange, error.UnexpectedMessage, 10 },
        .{ .exchange_first, error.UnexpectedMessage, 10 },
        .{ .explicit_curve, error.UnsupportedParams, 40 },
        .{ .wrong_group, error.UnsupportedParams, 47 },
        .{ .off_curve, error.HandshakeFailed, 47 },
        .{ .zero_point, error.HandshakeFailed, 47 },
        .{ .bad_signature, error.CertInvalid, 51 },
        .{ .sha1, error.UnsupportedParams, 47 },
        .{ .rsa_scheme, error.UnsupportedParams, 47 },
        .{ .short_exchange, error.BadRecord, 50 },
        .{ .asks_twice, error.UnexpectedMessage, 10 },
        .{ .long_done, error.BadRecord, 50 },
        .{ .early_change, error.UnexpectedMessage, 10 },
        .{ .after_done, error.UnexpectedMessage, 10 },
        .{ .bad_finished, error.HandshakeFailed, 51 },
        .{ .short_finished, error.BadRecord, 50 },
        .{ .no_change, error.UnexpectedMessage, 10 },
        .{ .change_twice, error.BadRecord, 50 },
        .{ .data_first, error.UnexpectedMessage, 10 },
        .{ .after_finished, error.UnexpectedMessage, 10 },
        .{ .broken_tag, error.DecryptFailed, 20 },
    }) |case| {
        errdefer std.debug.print("fault: {s}\n", .{@tagName(case[0])});
        var server: Server = .{ .setup = .{ .fault = case[0], .group = if (case[0] == .off_curve) 0x0017 else 0x001D } };
        var client: tls.Client = undefined;
        try testing.expectError(case[1], connect(&client, &server, usual));
        try testing.expect(client.failed());
        try testing.expectEqual(case[2], try server.alertOf(client.goodbye()));
    }
}

test "tls12: a connection that ends early is not done" {
    var server: Server = .{ .setup = .{} };
    var client: tls.Client = undefined;
    try client.init(usual, &entropy);
    var out: [tls.Client.MAX_OUTPUT]u8 = undefined;
    server.greet(out[0..try client.start(&out)]);
    const all = server.sent();
    // One byte short: the last record is asked for, nothing is answered.
    const step = try client.feed(all[0 .. all.len - 1], &out);
    try testing.expectEqual(@as(usize, 0), step.written);
    try testing.expect(step.consumed < all.len);
    try testing.expect(!client.done());
}

test "tls12: without the option it is neither offered nor taken" {
    var opts = usual;
    opts.tls12 = false;
    var server: Server = .{ .setup = .{} };
    var client: tls.Client = undefined;
    try client.init(opts, &entropy);
    var out: [tls.Client.MAX_OUTPUT]u8 = undefined;
    const hello = out[0..try client.start(&out)];
    try testing.expect(std.mem.indexOf(u8, hello, &.{ 0xC0, 0x2F }) == null);
    try testing.expect(std.mem.indexOf(u8, hello, &.{ 0, 43, 0, 3, 2, 3, 4 }) != null);
    server.greet(hello);
    try testing.expectError(error.UnsupportedParams, client.feed(server.sent(), &out));
    try testing.expectEqual(@as(usize, 0), client.goodbye().len);
}

test "tls12: the server's alert is kept and not answered" {
    var client: tls.Client = undefined;
    try client.init(usual, &entropy);
    var out: [tls.Client.MAX_OUTPUT]u8 = undefined;
    _ = try client.start(&out);
    try testing.expectError(error.HandshakeFailed, client.feed(&.{ 21, 3, 3, 0, 2, 2, 40 }, &out));
    try testing.expectEqual(@as(?u8, 40), client.alertReceived());
    try testing.expectEqual(@as(usize, 0), client.goodbye().len);
}

test "tls12: why a certificate was refused" {
    const Case = struct { []const u8, i64, tls.CertTrouble, u8 };
    for ([_]Case{
        .{ site, 2100000000, .{ .why = .expired, .date = 2082758400 }, 45 },
        .{ site, 1000, .{ .why = .not_yet, .date = 1767225600 }, 42 },
        .{ "elsewhere.test", today, .{ .why = .other_name }, 42 },
    }) |case| {
        var opts = usual;
        opts.hostname = case[0];
        opts.now = case[1];
        var server: Server = .{ .setup = .{} };
        var client: tls.Client = undefined;
        try testing.expectError(error.CertInvalid, connect(&client, &server, opts));
        try testing.expectEqual(case[2], client.certTrouble().?);
        try testing.expectEqual(case[3], try server.alertOf(client.goodbye()));
    }
    // From an authority that is not on the list.
    var opts = usual;
    opts.roots_fn = vecRoots;
    var server: Server = .{ .setup = .{} };
    var client: tls.Client = undefined;
    try testing.expectError(error.CertInvalid, connect(&client, &server, opts));
    try testing.expectEqual(tls.CertWhy.untrusted, client.certTrouble().?.why);
    // A signature that is not the leaf's is no fault of the chain.
    server = .{ .setup = .{ .fault = .bad_signature } };
    try testing.expectError(error.CertInvalid, connect(&client, &server, usual));
    try testing.expect(client.certTrouble() == null);
}

test "tls12: after the handshake" {
    var server: Server = .{ .setup = .{ .suite = 0xCCA9 } };
    var client: tls.Client = undefined;
    try connect(&client, &server, usual);
    // The server would like to start over (not answered), then goes on.
    server.protect(22, &.{ 0, 0, 0, 0 });
    server.protect(21, &.{ 1, 100 });
    server.protect(23, "data");
    server.protect(21, &.{ 2, 80 });
    var pipe: Pipe = .{ .in = server.sent() };
    var conn = client.conn(pipe.transport());
    var got: [16]u8 = undefined;
    try testing.expectEqualStrings("data", got[0..try conn.read(&got)]);
    // An error alert is not the end of the stream, and gets no goodbye.
    try testing.expectError(error.HandshakeFailed, conn.read(&got));
    conn.close();
    try testing.expectEqual(@as(usize, 0), pipe.out_len);

    // Any other handshake message is refused.
    server.protect(22, &.{ 4, 0, 0, 0 });
    pipe = .{ .in = server.sent() };
    conn = client.conn(pipe.transport());
    conn.server_app.seq = server.pair.server.seq - 1;
    try testing.expectError(error.UnexpectedMessage, conn.read(&got));
    // Our own end is said.
    conn.close();
    const bye = pipe.out[0..pipe.out_len];
    const end = try tls12.openRecord(&server.pair.client, bye);
    try testing.expectEqualSlices(u8, &.{ 1, 0 }, end.content);
}
