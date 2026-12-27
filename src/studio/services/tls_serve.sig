//! TLS 1.3 for the server's side of a `net_socket.Stream`: a certificate
//! and key of the user's own, and the layer that a connection then reads
//! and writes through. The key must be of the kind P-256, which is what the
//! signing here can do; others are refused by name.
const std = @import("std");
const tlsc = @import("tls_client");
const net = @import("net_socket.sig");
const tls = tlsc.server;

pub const LoadError = error{ NoCertificate, NoKey, NotP256, KeyDoesNotFit, CertificateNotUsable, TooLarge };
const max_chain = 6;
/// Of all certificates together: the first answer has to fit into `Layer.out`.
const max_der = 12 << 10;

pub const Identity = struct {
    der: [max_der]u8 = undefined,
    chain: [max_chain][]const u8 = undefined,
    inner: tls.Identity = undefined,

    /// `self` keeps what the connections use: it must stay in place.
    /// `certificate`: the server's own first, then those that vouch for it.
    pub fn load(self: *Identity, certificate: []const u8, key: []const u8) LoadError!void {
        var used: usize = 0;
        var n: usize = 0;
        var rest = certificate;
        while (block(&rest, "CERTIFICATE")) |body| {
            if (n == max_chain) return error.TooLarge;
            const one = decode(body, self.der[used..]) orelse return if (body.len / 4 * 3 > max_der - used) error.TooLarge else error.CertificateNotUsable;
            self.chain[n] = one;
            used += one.len;
            n += 1;
        }
        if (n == 0) return error.NoCertificate;
        var raw: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw);
        var words = key;
        const text = block(&words, "EC PRIVATE KEY") orelse block(&words, "PRIVATE KEY") orelse {
            words = key;
            return if (block(&words, "RSA PRIVATE KEY") != null) error.NotP256 else error.NoKey;
        };
        var secret = secretOf(decode(text, &raw) orelse return error.NoKey) orelse return error.NotP256;
        defer std.crypto.secureZero(u8, &secret);
        const leaf = tlsc.x509.parse(self.chain[0]) catch return error.CertificateNotUsable;
        if (leaf.key_alg != .ecdsa_p256) return error.NotP256;
        self.inner = tls.Identity.init(self.chain[0..n], &secret) catch |err| return if (err == error.InvalidPrivateKey) error.KeyDoesNotFit else error.CertificateNotUsable;
        if (self.inner.flightOutputBytes() > Layer.out_bytes or self.inner.flightScratchBytes() > Layer.scratch_bytes) return error.TooLarge;
    }
    pub fn wipe(self: *Identity) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&self.inner.key_pair));
    }
};
pub fn explain(err: LoadError) []const u8 {
    return switch (err) {
        error.NoCertificate => "The certificate file has no certificate in PEM form.",
        error.NoKey => "The key file has no key in PEM form, or it is protected with a password.",
        error.NotP256 => "Only certificates and keys of the kind P-256 (prime256v1) can be used here.",
        error.KeyDoesNotFit => "The key does not belong to the certificate.",
        error.CertificateNotUsable => "This certificate can not be used for a server.",
        error.TooLarge => "The certificate file holds too much.",
    };
}

/// The next "-----BEGIN name-----" block; `rest` goes on after it.
fn block(rest: *[]const u8, comptime name: []const u8) ?[]const u8 {
    const begin = "-----BEGIN " ++ name ++ "-----";
    const at = (std.mem.find(u8, rest.*, begin) orelse return null) + begin.len;
    const len = std.mem.find(u8, rest.*[at..], "-----END " ++ name ++ "-----") orelse return null;
    defer rest.* = rest.*[at + len ..];
    return rest.*[at..][0..len];
}
fn decode(body: []const u8, out: []u8) ?[]const u8 {
    const d = std.base64.standard.decoderWithIgnore(" \r\n\t");
    const n = d.decode(out, body) catch return null;
    return if (n == 0) null else out[0..n];
}
/// The number in an ECPrivateKey, alone or within a PKCS#8 key: version 1,
/// then 32 bytes. That it is the right one shows against the certificate.
fn secretOf(der: []const u8) ?[32]u8 {
    const head = [_]u8{ 0x02, 0x01, 0x01, 0x04, 0x20 };
    const at = (std.mem.find(u8, der, &head) orelse return null) + head.len;
    return if (der.len - at < 32) null else der[at..][0..32].*;
}

/// One connection's own part. Large: it lives beside the connection.
pub const Layer = struct {
    const out_bytes = 40 << 10;
    const scratch_bytes = 20 << 10;
    const in_bytes = 5 + (1 << 14) + 256;
    const piece = 1 << 14;

    keys: ?tls.Application = null,
    in: [in_bytes]u8 = undefined,
    in_len: usize = 0,
    /// Of the record at the start of `in` that was opened: what of its
    /// words is still to be read, and its whole length.
    plain_at: usize = 0,
    plain_len: usize = 0,
    record_len: usize = 0,
    ended: bool = false,
    hello: [8 << 10]u8 = undefined,
    scratch: [scratch_bytes]u8 = undefined,
    out: [out_bytes]u8 = undefined,

    pub fn reset(self: *Layer) void {
        if (self.keys) |*k| k.close();
        self.keys = null;
        self.in_len = 0;
        self.plain_len = 0;
        self.record_len = 0;
        self.ended = false;
    }
    pub fn pending(self: *const Layer) bool {
        return self.plain_len != 0;
    }

    pub const Failed = net.Error || error{ NotTls, Refused };
    /// `stream` must have its clocks set. `NotTls`: the client speaks plain
    /// HTTP, and nothing was answered yet.
    pub fn accept(self: *Layer, stream: *net.Stream, identity: *const Identity) Failed!void {
        self.reset();
        var server = tls.Server.init(&identity.inner, &self.hello);
        defer server.close();
        while (server.phase != .established) {
            if (server.phase == .server_flight) {
                const flight = server.emitFlight(&self.scratch, &self.out) catch return error.Refused;
                try stream.writeRaw(flight);
                continue;
            }
            if (self.in_len > 0 and std.ascii.isUpper(self.in[0])) return error.NotTls;
            const got = server.receive(self.in[0..self.in_len]) catch return error.Refused;
            switch (got) {
                .consumed => |n| self.drop(n),
                .need => {
                    const n = try stream.readRaw(self.in[self.in_len..]);
                    if (n == 0) return error.RecvFailed;
                    self.in_len += n;
                },
            }
        }
        self.keys = server.takeApplication() catch return error.Refused;
    }
    fn drop(self: *Layer, n: usize) void {
        std.mem.copyForwards(u8, self.in[0 .. self.in_len - n], self.in[n..self.in_len]);
        self.in_len -= n;
    }

    /// Opens the record at the start of `in`, when all of it is here.
    /// False: more bytes are needed.
    fn open(self: *Layer) net.Error!bool {
        if (self.record_len != 0) {
            self.drop(self.record_len);
            self.record_len = 0;
        }
        if (self.in_len < 5) return false;
        const total = 5 + @as(usize, std.mem.readInt(u16, self.in[3..5], .big));
        if (total > in_bytes) return error.RecvFailed;
        if (self.in_len < total) return false;
        self.record_len = total;
        switch (self.keys.?.open(self.in[0..total]) catch return error.RecvFailed) {
            .data => |d| {
                self.plain_at = @intFromPtr(d.ptr) - @intFromPtr(&self.in);
                self.plain_len = d.len;
            },
            .close_notify => self.ended = true,
            .handshake_fragment, .key_update, .user_canceled => {},
        }
        return true;
    }
    fn take(self: *Layer, out: []u8) usize {
        const n = @min(out.len, self.plain_len);
        @memcpy(out[0..n], self.in[self.plain_at..][0..n]);
        self.plain_at += n;
        self.plain_len -= n;
        return n;
    }

    pub fn read(self: *Layer, stream: *net.Stream, out: []u8) net.Error!usize {
        while (true) {
            if (self.plain_len != 0) return self.take(out);
            if (self.ended) return 0;
            if (try self.open()) continue;
            // (what came stays here when the time runs out)
            const n = try stream.readRaw(self.in[self.in_len..]);
            if (n == 0) {
                self.ended = true;
                return 0;
            }
            self.in_len += n;
        }
    }
    pub fn write(self: *Layer, stream: *net.Stream, bytes: []const u8) net.Error!void {
        const keys = &self.keys.?;
        var rest = bytes;
        while (rest.len != 0) {
            if (keys.needsUpdateBeforeData()) try stream.writeRaw(keys.sealUpdate(&self.out, false) catch return error.SendFailed);
            const n = @min(rest.len, piece);
            @memcpy(self.out[5..][0..n], rest[0..n]);
            try stream.writeRaw(keys.sealData(&self.out, n) catch return error.SendFailed);
            rest = rest[n..];
        }
    }
    /// Whether the other side said goodbye or left. Reads only what is there.
    pub fn gone(self: *Layer, stream: *net.Stream) bool {
        while (true) {
            if (self.plain_len != 0) return false;
            if (self.ended) return true;
            if (self.open() catch return true) continue;
            const n = (stream.readNow(self.in[self.in_len..]) catch return true) orelse return false;
            if (n == 0) return true;
            self.in_len += n;
        }
    }
    pub fn goodbye(self: *Layer, stream: *net.Stream) void {
        const keys = if (self.keys) |*k| k else return;
        const last = keys.sealAlert(&self.out, 0) catch return;
        stream.writeRaw(last) catch {};
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const pki = tlsc.test_pki;
fn pem(comptime name: []const u8, der: []const u8, out: []u8) []const u8 {
    const head = "-----BEGIN " ++ name ++ "-----\n";
    @memcpy(out[0..head.len], head);
    const body = std.base64.standard.Encoder.encode(out[head.len..], der);
    const tail = "\n-----END " ++ name ++ "-----\n";
    @memcpy(out[head.len + body.len ..][0..tail.len], tail);
    return out[0 .. head.len + body.len + tail.len];
}
/// The files of the made-up authority that the TLS client's tests use.
pub fn testFiles(certificate: []u8, key: []u8) [2][]const u8 {
    const a = pem("CERTIFICATE", &pki.leaf_der, certificate);
    const b = pem("CERTIFICATE", &pki.inter_der, certificate[a.len..]);
    const der = [_]u8{ 0x30, 0x25, 0x02, 0x01, 0x01, 0x04, 0x20 } ++ pki.leaf_priv;
    return .{ certificate[0 .. a.len + b.len], pem("EC PRIVATE KEY", &der, key) };
}
test "tls_serve: which files are taken" {
    const T = struct {
        var id: Identity = .{};
        var cert: [8192]u8 = undefined;
        var other: [8192]u8 = undefined;
        var key: [1024]u8 = undefined;
    };
    const files = testFiles(&T.cert, &T.key);
    try T.id.load(files[0], files[1]);
    try std.testing.expectEqual(2, T.id.inner.chain.len);
    try std.testing.expectError(error.NoCertificate, T.id.load(files[1], files[1]));
    try std.testing.expectError(error.NoKey, T.id.load(files[0], files[0]));
    try std.testing.expectError(error.NotP256, T.id.load(files[0], "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----"));
    var wrong: [1024]u8 = undefined;
    const der = [_]u8{ 0x30, 0x25, 0x02, 0x01, 0x01, 0x04, 0x20 } ++ @as([32]u8, @splat(7));
    try std.testing.expectError(error.KeyDoesNotFit, T.id.load(files[0], pem("EC PRIVATE KEY", &der, &wrong)));
}
