//! Private, caller-buffered TLS 1.3 server exchange for a configured P-256
//! identity. The transport owns I/O, timers, and alert transmission.
const std = @import("std");
const entropy = @import("entropy");
const sha256 = @import("sha256");
const x25519 = @import("x25519");
const key_schedule = @import("tls13_keys").KeySchedule;
const hello = @import("client_hello.sig");
const record = @import("record.sig");
const application = @import("application.sig");
const x509 = @import("x509.sig");

const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const P256 = std.crypto.ecc.P256;
const suite = record.SUITE_AES128.id;
const max_session_id = 32;
/// key_share (4 + group 2 + length 2 + public key) and supported_versions (6).
fn serverHelloExtensionBytes(group: hello.Group) usize {
    return 4 + 4 + group.shareBytes() + 6;
}
fn serverHelloBodyBytes(group: hello.Group) usize {
    return 2 + 32 + 1 + 2 + 1 + 2 + serverHelloExtensionBytes(group);
}
const server_hello_body_bytes = serverHelloBodyBytes(.secp256r1); // the largest
/// Server random 32, X25519 secret 32, P-256 seed 48 (reduced mod n), ECDSA noise.
const entropy_bytes = 64 + 48 + Ecdsa.noise_length;
const handshake_header_bytes = 4;
const verify_bytes = 32;
const finished_bytes = handshake_header_bytes + verify_bytes;
const certificate_list_limit = std.math.maxInt(u24) - 4;
const record_overhead = record.header_bytes + 1 + 16;
const compatibility_ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
/// SHA-256("HelloRetryRequest"): a ServerHello with this random is an HRR.
const hello_retry_random = [32]u8{
    0xCF, 0x21, 0xAD, 0x74, 0xE5, 0x9A, 0x61, 0x11, 0xBE, 0x1D, 0x8C, 0x02, 0x1E, 0x65, 0xB8, 0x91,
    0xC2, 0xA2, 0x11, 0x16, 0x7A, 0xBB, 0x8C, 0x5E, 0x07, 0x9E, 0x09, 0xE2, 0xC8, 0xA8, 0x33, 0x9C,
};
/// HRR key_share carries only the selected NamedGroup (4.2.8): 4 + 2 bytes.
const hello_retry_body_bytes = 2 + 32 + 1 + 2 + 1 + 2 + (4 + 2) + 6;
/// Synthetic handshake message replacing ClientHello1 in the transcript (4.4.1).
const message_hash_type: u8 = 254;
const certificate_verify_prefix = ([_]u8{0x20} ** 64) ++ "TLS 1.3, server CertificateVerify\x00";

pub const Error = hello.Error || application.Error || error{
    InvalidCertificate,
    InvalidPrivateKey,
    EntropyUnavailable,
    InvalidPeerKey,
    SigningFailed,
    BadFinished,
    InvalidAlpnProtocol,
    NoApplicationProtocol,
    MissingAlpnExtension,
};

/// Borrow immutable DER leaf-first chain bytes for all referencing exchanges.
pub const Identity = struct {
    chain: []const []const u8,
    key_pair: Ecdsa.KeyPair,
    certificate_list_bytes: usize,

    pub fn init(chain: []const []const u8, private_key: *const [32]u8) Error!Identity {
        if (chain.len == 0) return error.InvalidCertificate;
        var certificate_list_bytes: usize = 0;
        for (chain, 0..) |der, index| {
            if (der.len == 0 or der.len > certificate_list_limit - certificate_list_bytes) return error.InvalidCertificate;
            if (certificate_list_limit - certificate_list_bytes - der.len < 5) return error.InvalidCertificate;
            if (index != 0) _ = x509.parse(der) catch return error.InvalidCertificate;
            certificate_list_bytes += der.len + 5;
        }
        const leaf = x509.parse(chain[0]) catch return error.InvalidCertificate;
        if (leaf.key_alg != .ecdsa_p256 or leaf.unknown_critical or leaf.is_ca) return error.InvalidCertificate;
        if (leaf.has_key_usage and leaf.key_usage & x509.KU_DIGITAL_SIGNATURE == 0) return error.InvalidCertificate;
        if (leaf.has_eku and !leaf.eku_server_auth and !leaf.eku_any) return error.InvalidCertificate;
        const secret = Ecdsa.SecretKey.fromBytes(private_key.*) catch return error.InvalidPrivateKey;
        const key_pair = Ecdsa.KeyPair.fromSecretKey(secret) catch return error.InvalidPrivateKey;
        if (!std.mem.eql(u8, leaf.ec_point, &key_pair.public_key.toUncompressedSec1())) return error.InvalidPrivateKey;
        return .{ .chain = chain, .key_pair = key_pair, .certificate_list_bytes = certificate_list_bytes };
    }

    pub fn flightScratchBytes(self: *const Identity) usize {
        const encrypted_extensions = handshake_header_bytes + 2;
        const certificate = handshake_header_bytes + 4 + self.certificate_list_bytes;
        const certificate_verify = handshake_header_bytes + 4 + Ecdsa.Signature.der_encoded_length_max;
        return encrypted_extensions + certificate + certificate_verify + finished_bytes;
    }

    pub fn flightOutputBytes(self: *const Identity) usize {
        return flightOutputCapacity(self.flightScratchBytes());
    }
};

fn flightOutputCapacity(protected: usize) usize {
    const server_hello = record.header_bytes + handshake_header_bytes + server_hello_body_bytes + max_session_id;
    const chunks = (protected + record.max_plaintext_bytes - 1) / record.max_plaintext_bytes;
    return server_hello + compatibility_ccs.len + protected + chunks * record_overhead;
}

/// One configured opaque protocol, borrowed immutably until the exchange ends.
pub const Alpn = struct { protocol: []const u8, required: bool = false };

/// A fatal alert sent before ServerHello and before record protection is active.
pub const no_application_protocol_alert = [_]u8{ 21, 3, 3, 0, 2, 2, 120 };
pub const missing_alpn_extension_alert = [_]u8{ 21, 3, 3, 0, 2, 2, 109 };

pub const Phase = enum { client_hello, server_flight, client_finished, established, transferred, failed };
pub const FrameRead = union(enum) {
    need: usize,
    consumed: usize,
};
pub const Application = application.Application;

pub const Server = struct {
    identity: *const Identity,
    hello_buffer: []u8,
    alpn: ?Alpn = null,
    alpn_matched: bool = false,
    hello_len: usize = 0,
    parsed: ?hello.Hello = null,
    phase: Phase = .client_hello,
    client_handshake: ?record.RecordKeys = null,
    expected_finished: [verify_bytes]u8 = @splat(0),
    finished: [finished_bytes]u8 = undefined,
    finished_len: usize = 0,
    application: ?Application = null,
    /// After a HelloRetryRequest: message_hash(ClientHello1) || HRR, the
    /// group the second ClientHello must share, and its legacy_session_id.
    retry_transcript: ?sha256.Sha256 = null,
    retry_group: hello.Group = .x25519,
    retry_session: [max_session_id]u8 = undefined,
    retry_session_len: usize = 0,
    /// The compatibility ChangeCipherSpec goes out at most once (D.4).
    ccs_sent: bool = false,
    /// One client ChangeCipherSpec is accepted before ClientHello2.
    peer_ccs_seen: bool = false,

    /// The caller retains both objects and uses distinct stream and flight buffers.
    pub fn init(identity: *const Identity, hello_buffer: []u8) Server {
        return .{ .identity = identity, .hello_buffer = hello_buffer };
    }

    pub fn initWithAlpn(identity: *const Identity, hello_buffer: []u8, alpn: ?Alpn) Error!Server {
        if (alpn) |policy| {
            if (policy.protocol.len == 0 or policy.protocol.len > 255) return error.InvalidAlpnProtocol;
            if (overlaps(policy.protocol, hello_buffer)) return error.BadRecord;
        }
        var server = init(identity, hello_buffer);
        server.alpn = alpn;
        return server;
    }

    pub fn flightScratchBytes(self: *const Server) usize {
        return self.identity.flightScratchBytes() + if (self.alpn) |policy| alpnBytes(policy.protocol) else 0;
    }

    pub fn flightOutputBytes(self: *const Server) usize {
        return flightOutputCapacity(self.flightScratchBytes());
    }

    fn alpnBytes(protocol: []const u8) usize {
        return 2 + 2 + 2 + 1 + protocol.len;
    }

    /// The successful selection is exposed after Finished authentication.
    pub fn selectedAlpn(self: *const Server) ?[]const u8 {
        if (self.phase != .established and self.phase != .transferred) return null;
        return if (self.alpn_matched) self.alpn.?.protocol else null;
    }

    /// Consume only the first complete record. On .need, keep the input prefix
    /// and append bytes until the required total is available.
    pub fn receive(self: *Server, input: []u8) Error!FrameRead {
        errdefer self.close();
        if (self.phase != .client_hello and self.phase != .client_finished) return error.UnexpectedMessage;
        if (overlaps(input, self.hello_buffer)) return error.BadRecord;
        if (self.alpn) |policy| if (overlaps(input, policy.protocol)) return error.BadRecord;
        const total = switch (try record.frame(input)) {
            .incomplete => |need| return .{ .need = need },
            .complete => |length| length,
        };
        const frame = input[0..total];
        switch (self.phase) {
            .client_hello => try self.receiveHello(frame),
            .client_finished => try self.receiveFinished(frame),
            else => unreachable,
        }
        return .{ .consumed = total };
    }

    fn receiveHello(self: *Server, frame: []const u8) Error!void {
        // A middlebox-compatible client may send its ChangeCipherSpec right
        // after the HelloRetryRequest, never inside a fragmented hello.
        if (frame[0] == 20 and self.retry_transcript != null and self.hello_len == 0 and !self.peer_ccs_seen) {
            if (!std.mem.eql(u8, frame[record.header_bytes..], &.{1})) return error.UnexpectedMessage;
            self.peer_ccs_seen = true;
            return;
        }
        if (frame[0] != 22) return error.UnexpectedMessage;
        const bytes = frame[record.header_bytes..];
        if (bytes.len > record.max_plaintext_bytes) return error.RecordOverflow;
        if (bytes.len > self.hello_buffer.len - self.hello_len) return error.BufferTooSmall;
        @memcpy(self.hello_buffer[self.hello_len..][0..bytes.len], bytes);
        self.hello_len += bytes.len;
        if (self.hello_buffer[0] != 1) return error.UnexpectedMessage;
        if (self.hello_len < handshake_header_bytes) return;
        const length = handshake_header_bytes + @as(usize, std.mem.readInt(u24, self.hello_buffer[1..4], .big));
        if (length > self.hello_buffer.len) return error.BufferTooSmall;
        if (self.hello_len < length) return;
        if (self.hello_len != length) return error.UnexpectedMessage;
        const parsed = try hello.parseWithAlpn(self.hello_buffer[handshake_header_bytes..length],
            if (self.alpn) |policy| policy.protocol else null);
        if (self.retry_transcript != null) {
            // ClientHello2 (4.1.2): exactly one share, for the requested group,
            // same legacy_session_id. Only one HelloRetryRequest per connection.
            if (parsed.retry or parsed.group != self.retry_group or parsed.share_count != 1 or
                !std.mem.eql(u8, parsed.session_id, self.retry_session[0..self.retry_session_len]))
                return error.IllegalParameter;
        }
        if (self.alpn) |policy| {
            if (parsed.alpn_match) |matched| {
                if (!matched) return error.NoApplicationProtocol;
                self.alpn_matched = true;
            } else if (policy.required) return error.MissingAlpnExtension;
        }
        self.parsed = parsed;
        self.phase = .server_flight;
    }

    /// Generate a fresh ephemeral server flight into caller-owned buffers.
    /// The sender writes the returned bytes in order before consuming client Finished.
    /// When the ClientHello had no usable key share the returned bytes are a
    /// HelloRetryRequest instead and the phase returns to `.client_hello` for
    /// the second ClientHello; the same buffers serve the later full flight.
    pub fn emitFlight(self: *Server, scratch: []u8, output: []u8) Error![]const u8 {
        errdefer self.close();
        if (self.phase != .server_flight) return error.UnexpectedMessage;
        if (scratch.len < self.flightScratchBytes() or output.len < self.flightOutputBytes()) return error.BufferTooSmall;
        if (overlaps(scratch, output) or overlaps(scratch, self.hello_buffer) or overlaps(output, self.hello_buffer)) return error.BadRecord;
        if (self.alpn) |policy| {
            if (overlaps(scratch, policy.protocol) or overlaps(output, policy.protocol)) return error.BadRecord;
        }
        var random: [entropy_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &random);
        entropy.fill(&random) catch return error.EntropyUnavailable;
        return self.emitWithEntropy(scratch, output, &random);
    }

    fn emitWithEntropy(self: *Server, scratch: []u8, output: []u8, random: *const [entropy_bytes]u8) Error![]const u8 {
        const parsed = self.parsed.?;
        if (parsed.retry) return self.emitHelloRetry(output);
        var public_key: [65]u8 = undefined;
        var shared: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &shared);
        try keyExchange(&parsed, random[32..112], &public_key, &shared);

        var outgoing: Writer = .{ .bytes = output };
        try writeServerHello(&outgoing, parsed.session_id, random[0..32], parsed.group, public_key[0..parsed.group.shareBytes()]);
        var transcript = self.retry_transcript orelse sha256.Sha256.init();
        transcript.update(self.hello_buffer[0..self.hello_len]);
        transcript.update(outgoing.written()[record.header_bytes..]);
        if (parsed.session_id.len != 0 and !self.ccs_sent) {
            try outgoing.put(&compatibility_ccs);
            self.ccs_sent = true;
        }

        var schedule = key_schedule.init(null);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&schedule));
        var client_secret: [32]u8 = undefined;
        var server_secret: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &client_secret);
        defer std.crypto.secureZero(u8, &server_secret);
        const first_hash = digest(transcript);
        schedule.deriveHandshakeSecrets(&shared, &first_hash, &client_secret, &server_secret);
        var sending = try record.keysForSuite(suite, &server_secret);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sending));
        self.client_handshake = try record.keysForSuite(suite, &client_secret);

        var flight: Writer = .{ .bytes = scratch };
        try self.writeEncryptedExtensions(&flight);
        try self.writeCertificate(&flight);
        transcript.update(flight.written());
        try self.writeCertificateVerify(&flight, &transcript, random[112..][0..Ecdsa.noise_length].*);

        const server_hash = digest(transcript);
        const server_finished = key_schedule.computeFinished(&server_secret, &server_hash);
        const finished_start = flight.used;
        try flight.handshake(20, server_finished.len);
        try flight.put(&server_finished);
        transcript.update(flight.written()[finished_start..]);
        const application_hash = digest(transcript);
        self.expected_finished = key_schedule.computeFinished(&client_secret, &application_hash);
        schedule.deriveApplicationSecrets(&application_hash, &client_secret, &server_secret);
        self.application = try Application.init(suite, &server_secret, &client_secret);

        var body = flight.written();
        while (body.len != 0) {
            const take = @min(body.len, record.max_plaintext_bytes);
            const buffer = outgoing.bytes[outgoing.used..];
            if (buffer.len < take + record_overhead) return error.BufferTooSmall;
            @memcpy(buffer[record.header_bytes..][0..take], body[0..take]);
            const sealed = try sending.sealProtected(buffer, .handshake, take, 0);
            outgoing.used += sealed.len;
            body = body[take..];
        }
        self.parsed = null;
        self.retry_transcript = null;
        self.phase = .client_finished;
        return outgoing.written();
    }

    /// RFC 8446 4.1.4: ask for a share of `parsed.group`, then restart the
    /// transcript as message_hash(Hash(ClientHello1)) || HelloRetryRequest.
    fn emitHelloRetry(self: *Server, output: []u8) Error![]const u8 {
        const parsed = self.parsed.?;
        if (self.retry_transcript != null) return error.IllegalParameter;
        var outgoing: Writer = .{ .bytes = output };
        try writeServerHello(&outgoing, parsed.session_id, &hello_retry_random, parsed.group, null);
        var first = sha256.Sha256.init();
        first.update(self.hello_buffer[0..self.hello_len]);
        const first_hash = first.final();
        var transcript = sha256.Sha256.init();
        transcript.update(&.{ message_hash_type, 0, 0, first_hash.len });
        transcript.update(&first_hash);
        transcript.update(outgoing.written()[record.header_bytes..]);
        if (parsed.session_id.len != 0) {
            try outgoing.put(&compatibility_ccs);
            self.ccs_sent = true;
        }
        @memcpy(self.retry_session[0..parsed.session_id.len], parsed.session_id);
        self.retry_session_len = parsed.session_id.len;
        self.retry_group = parsed.group;
        self.retry_transcript = transcript;
        self.parsed = null;
        self.alpn_matched = false;
        self.hello_len = 0;
        self.phase = .client_hello;
        return outgoing.written();
    }

    fn writeEncryptedExtensions(self: *const Server, flight: *Writer) Error!void {
        const protocol = if (self.alpn_matched) self.alpn.?.protocol else "";
        const extensions = if (protocol.len != 0) alpnBytes(protocol) else 0;
        try flight.handshake(8, 2 + extensions);
        try flight.uint(u16, @intCast(extensions));
        if (protocol.len == 0) return;
        try flight.uint(u16, hello.alpn_extension);
        try flight.uint(u16, @intCast(3 + protocol.len));
        try flight.uint(u16, @intCast(1 + protocol.len));
        try flight.uint(u8, @intCast(protocol.len));
        try flight.put(protocol);
    }

    fn writeCertificate(self: *const Server, flight: *Writer) Error!void {
        const bytes = self.identity.certificate_list_bytes;
        try flight.handshake(11, 4 + bytes);
        try flight.uint(u8, 0);
        try flight.uint(u24, @intCast(bytes));
        for (self.identity.chain) |der| {
            try flight.uint(u24, @intCast(der.len));
            try flight.put(der);
            try flight.uint(u16, 0);
        }
    }

    fn writeCertificateVerify(self: *const Server, flight: *Writer, transcript: *sha256.Sha256, noise: [Ecdsa.noise_length]u8) Error!void {
        var signed: [certificate_verify_prefix.len + 32]u8 = undefined;
        @memcpy(signed[0..certificate_verify_prefix.len], certificate_verify_prefix[0..]);
        const hash = digest(transcript.*);
        @memcpy(signed[certificate_verify_prefix.len..], &hash);
        const signature = self.identity.key_pair.sign(&signed, noise) catch return error.SigningFailed;
        var der: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const encoded = signature.toDer(&der);
        const start = flight.used;
        try flight.handshake(15, 4 + encoded.len);
        try flight.uint(u16, 0x0403);
        try flight.uint(u16, @intCast(encoded.len));
        try flight.put(encoded);
        transcript.update(flight.written()[start..]);
    }

    fn receiveFinished(self: *Server, frame: []u8) Error!void {
        if (frame[0] == 20) {
            if (!std.mem.eql(u8, frame[record.header_bytes..], &.{1})) return error.UnexpectedMessage;
            return;
        }
        const decoded = try self.client_handshake.?.openProtected(frame);
        if (decoded.content_type != .handshake) return error.UnexpectedMessage;
        if (decoded.content.len > self.finished.len - self.finished_len) return error.UnexpectedMessage;
        @memcpy(self.finished[self.finished_len..][0..decoded.content.len], decoded.content);
        self.finished_len += decoded.content.len;
        if (self.finished[0] != 20) return error.UnexpectedMessage;
        if (self.finished_len < handshake_header_bytes) return;
        if (!std.mem.eql(u8, self.finished[0..4], &.{ 20, 0, 0, verify_bytes })) return error.DecodeError;
        if (self.finished_len < self.finished.len) return;
        if (!std.crypto.timing_safe.eql([verify_bytes]u8, self.finished[4..].*, self.expected_finished)) return error.BadFinished;
        self.clearHandshake();
        self.phase = .established;
    }

    pub fn takeApplication(self: *Server) Error!Application {
        if (self.phase != .established) return error.UnexpectedMessage;
        const keys = self.application.?;
        self.clearApplication();
        self.phase = .transferred;
        return keys;
    }

    fn clearHandshake(self: *Server) void {
        if (self.client_handshake) |*keys| std.crypto.secureZero(u8, std.mem.asBytes(keys));
        self.client_handshake = null;
        std.crypto.secureZero(u8, &self.expected_finished);
        std.crypto.secureZero(u8, &self.finished);
    }

    fn clearApplication(self: *Server) void {
        if (self.application) |*keys| keys.close();
        self.application = null;
    }

    pub fn close(self: *Server) void {
        self.clearHandshake();
        self.clearApplication();
        self.parsed = null;
        self.retry_transcript = null;
        self.alpn_matched = false;
        self.phase = .failed;
    }
};

fn digest(transcript: sha256.Sha256) [32]u8 {
    var copy = transcript;
    return copy.final();
}

fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const left = @intFromPtr(a.ptr);
    const right = @intFromPtr(b.ptr);
    return if (left <= right) right - left < a.len else left - right < b.len;
}

const Writer = struct {
    bytes: []u8,
    used: usize = 0,

    fn put(self: *Writer, bytes: []const u8) Error!void {
        if (bytes.len > self.bytes.len - self.used) return error.BufferTooSmall;
        @memcpy(self.bytes[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
    }

    fn uint(self: *Writer, comptime T: type, value: T) Error!void {
        var bytes: [@bitSizeOf(T) / 8]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .big);
        return self.put(&bytes);
    }

    fn handshake(self: *Writer, message: u8, length: usize) Error!void {
        try self.uint(u8, message);
        try self.uint(u24, @intCast(length));
    }

    fn written(self: *const Writer) []const u8 {
        return self.bytes[0..self.used];
    }
};

/// Ephemeral key exchange for the client's chosen group. `secrets` holds the
/// X25519 secret (first 32 bytes) and a 48-byte P-256 seed (the rest).
fn keyExchange(parsed: *const hello.Hello, secrets: *const [80]u8, public_key: *[65]u8, shared: *[32]u8) Error!void {
    switch (parsed.group) {
        .x25519 => {
            public_key[0..32].* = x25519.publicKey(secrets[0..32]);
            shared.* = x25519.sharedSecret(secrets[0..32], parsed.key_share[0..32]);
            if (std.crypto.timing_safe.eql([32]u8, shared.*, @splat(0))) return error.InvalidPeerKey;
        },
        .secp256r1 => {
            // A uniform scalar in [0, n) from 48 bytes; zero is refused by mul.
            var scalar = P256.scalar.reduce48(secrets[32..80].*, .big);
            defer std.crypto.secureZero(u8, &scalar);
            const ours = P256.basePoint.mul(scalar, .big) catch return error.EntropyUnavailable;
            public_key.* = ours.toUncompressedSec1();
            // fromSec1 rejects points off the curve and the identity.
            const peer = P256.fromSec1(&parsed.key_share) catch return error.InvalidPeerKey;
            const point = peer.mul(scalar, .big) catch return error.InvalidPeerKey;
            shared.* = point.affineCoordinates().x.toBytes(.big);
        },
    }
}

/// A null `public_key` writes a HelloRetryRequest key_share (the group only).
fn writeServerHello(writer: *Writer, session_id: []const u8, random: *const [32]u8, group: hello.Group, public_key: ?[]const u8) Error!void {
    const body_bytes = session_id.len + if (public_key == null) hello_retry_body_bytes else serverHelloBodyBytes(group);
    try writer.uint(u8, 22);
    try writer.uint(u16, 0x0303);
    try writer.uint(u16, @intCast(handshake_header_bytes + body_bytes));
    try writer.handshake(2, body_bytes);
    try writer.uint(u16, 0x0303);
    try writer.put(random);
    try writer.uint(u8, @intCast(session_id.len));
    try writer.put(session_id);
    try writer.uint(u16, suite);
    try writer.uint(u8, 0);
    if (public_key) |share| {
        try writer.uint(u16, @intCast(serverHelloExtensionBytes(group)));
        try writer.uint(u16, 51);
        try writer.uint(u16, @intCast(4 + share.len));
        try writer.uint(u16, @intFromEnum(group));
        try writer.uint(u16, @intCast(share.len));
        try writer.put(share);
    } else {
        try writer.uint(u16, 6 + 6);
        try writer.uint(u16, 51);
        try writer.uint(u16, 2);
        try writer.uint(u16, @intFromEnum(group));
    }
    try writer.uint(u16, 43);
    try writer.uint(u16, 2);
    try writer.uint(u16, 0x0304);
}

test "ALPN accounts for an opaque selected protocol in its protected flight" {
    const testing = std.testing;
    var identity: Identity = undefined;
    identity.certificate_list_bytes = record.max_plaintext_bytes;
    var hello_buffer: [16]u8 = undefined;
    try testing.expectError(error.InvalidAlpnProtocol, Server.initWithAlpn(&identity, &hello_buffer, .{ .protocol = "" }));
    const oversized = [_]u8{1} ** 256;
    try testing.expectError(error.InvalidAlpnProtocol, Server.initWithAlpn(&identity, &hello_buffer, .{ .protocol = &oversized }));
    try testing.expectError(error.BadRecord, Server.initWithAlpn(&identity, &hello_buffer, .{ .protocol = hello_buffer[0..1] }));
    var server = try Server.initWithAlpn(&identity, &hello_buffer, .{ .protocol = "a\x00b" });
    try testing.expectEqual(identity.flightScratchBytes() + 10, server.flightScratchBytes());
    try testing.expect(server.flightOutputBytes() >= identity.flightOutputBytes() + 10);
    try testing.expect(server.selectedAlpn() == null);
    server.alpn_matched = true;
    var bytes: [16]u8 = undefined;
    var writer: Writer = .{ .bytes = &bytes };
    try server.writeEncryptedExtensions(&writer);
    try testing.expectEqualSlices(u8, &.{ 8, 0, 0, 12, 0, 10, 0, 16, 0, 6, 0, 4, 3, 'a', 0, 'b' }, writer.written());
    try testing.expect(server.selectedAlpn() == null);
    server.phase = .established;
    try testing.expectEqualSlices(u8, "a\x00b", server.selectedAlpn().?);
}

test "fragmented RFC 8448 ClientHello produces the published ServerHello and traffic secret" {
    const testing = std.testing;
    var client_message: [196]u8 = undefined;
    _ = try std.fmt.hexToBytes(&client_message,
        "010000c00303cb34ecb1e78163ba1c38c6dacb196a6dffa21a8d9912ec18a2ef6283024dece7000006130113031302010000910000000b" ++
            "0009000006736572766572ff01000100000a00140012001d0017001800190100010101020103010400230000003300260024001d0020" ++
            "99381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c002b0003020304000d0020001e040305030603" ++
            "020308040805080604010501060102010402050206020202002d00020101001c00024001");
    var server_message: [90]u8 = undefined;
    _ = try std.fmt.hexToBytes(&server_message,
        "020000560303a6af06a4121860dc5e6e60249cd34c95930c8ac5cb1434dac155772ed3e2692800130100002e00330024001d0020" ++
            "c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f002b00020304");
    var private_key: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&private_key, "b1580eeadf6dd589b8ef4f2d5652578cc810e9980191ec8d058308cea216a21e");
    var expected_traffic: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_traffic, "b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21");

    const identity: Identity = undefined;
    var assembled: [196]u8 = undefined;
    var server = Server.init(&identity, &assembled);
    var first: [record.header_bytes + 2]u8 = .{ 22, 3, 1, 0, 2, 0, 0 };
    @memcpy(first[record.header_bytes..], client_message[0..2]);
    try testing.expectEqual(FrameRead{ .need = record.header_bytes }, try server.receive(first[0..4]));
    try testing.expectEqual(FrameRead{ .need = first.len }, try server.receive(first[0..6]));
    try testing.expectEqual(FrameRead{ .consumed = first.len }, try server.receive(&first));
    try testing.expectEqual(Phase.client_hello, server.phase);
    var next: [record.header_bytes + client_message.len - 2]u8 = undefined;
    next[0..record.header_bytes].* = .{ 22, 3, 1, 0, client_message.len - 2 };
    @memcpy(next[record.header_bytes..], client_message[2..]);
    try testing.expectEqual(FrameRead{ .consumed = next.len }, try server.receive(&next));
    try testing.expectEqual(Phase.server_flight, server.phase);
    const parsed = server.parsed.?;

    var output: [record.header_bytes + server_message.len]u8 = undefined;
    var writer: Writer = .{ .bytes = &output };
    const public = x25519.publicKey(&private_key);
    try writeServerHello(&writer, parsed.session_id, server_message[6..38], parsed.group, &public);
    try testing.expectEqualSlices(u8, &server_message, writer.written()[record.header_bytes..]);
    var transcript = sha256.Sha256.init();
    transcript.update(server.hello_buffer[0..server.hello_len]);
    transcript.update(writer.written()[record.header_bytes..]);
    const hash = digest(transcript);
    const shared = x25519.sharedSecret(&private_key, parsed.key_share[0..32]);
    var schedule = key_schedule.init(null);
    var client: [32]u8 = undefined;
    var serving: [32]u8 = undefined;
    schedule.deriveHandshakeSecrets(&shared, &hash, &client, &serving);
    try testing.expectEqualSlices(u8, &expected_traffic, &client);
}

test "an authenticated record with wrong Finished closes the exchange" {
    const testing = std.testing;
    const identity: Identity = undefined;
    var hello_buffer: [256]u8 = undefined;
    var server = Server.init(&identity, &hello_buffer);
    const secret: [32]u8 = @splat(0x29);
    server.phase = .client_finished;
    server.client_handshake = try record.keysForSuite(suite, &secret);
    server.expected_finished = @splat(0x19);
    server.application = try Application.init(suite, &secret, &secret);
    try testing.expectError(error.UnexpectedMessage, server.takeApplication());
    var compat = compatibility_ccs;
    try testing.expectEqual(FrameRead{ .consumed = compatibility_ccs.len }, try server.receive(&compat));
    var wire: [finished_bytes + record_overhead]u8 = @splat(0);
    wire[record.header_bytes..][0..4].* = .{ 20, 0, 0, verify_bytes };
    var client = try record.keysForSuite(suite, &secret);
    const encrypted = try client.sealProtected(&wire, .handshake, finished_bytes, 0);
    try testing.expectError(error.BadFinished, server.receive(wire[0..encrypted.len]));
    try testing.expectEqual(Phase.failed, server.phase);
    try testing.expect(server.application == null);
    try testing.expect(server.client_handshake == null);
    try testing.expectError(error.UnexpectedMessage, server.takeApplication());
}

/// Frame one handshake message (header + body) as a plaintext record.
fn testHandshakeRecord(out: []u8, body: []const u8) []u8 {
    const length = handshake_header_bytes + body.len;
    out[0..5].* = .{ 22, 3, 1, @intCast(length >> 8), @intCast(length & 0xff) };
    out[5] = 1;
    std.mem.writeInt(u24, out[6..9], @intCast(body.len), .big);
    @memcpy(out[9..][0..body.len], body);
    return out[0 .. record.header_bytes + length];
}

const TestRetry = struct {
    identity: Identity,
    hello_buffer: [1024]u8 = undefined,
    scratch: [4096]u8 = undefined,
    output: [8192]u8 = undefined,
    wire: [1024]u8 = undefined,
    body: [512]u8 = undefined,
    server: Server = undefined,
    /// message_hash(ClientHello1) || HelloRetryRequest, as the client sees it.
    transcript: sha256.Sha256 = undefined,

    fn init(self: *TestRetry) !void {
        const pki = @import("testvec_pki.sig");
        self.identity = try Identity.init(&.{&pki.leaf_der}, &pki.leaf_priv);
        self.server = Server.init(&self.identity, &self.hello_buffer);
    }

    /// Send ClientHello1 and return the HelloRetryRequest output.
    fn retry(self: *TestRetry, session_id: []const u8, groups: []const u16, shares: []const [3]u16) ![]const u8 {
        const testing = std.testing;
        const first = testHandshakeRecord(&self.wire, hello.testHelloWith(&self.body, session_id, suite, groups, shares));
        try testing.expectEqual(FrameRead{ .consumed = first.len }, try self.server.receive(first));
        try testing.expectEqual(Phase.server_flight, self.server.phase);
        self.transcript = sha256.Sha256.init();
        self.transcript.update(&.{ message_hash_type, 0, 0, 32 });
        self.transcript.update(&sha256.hash(first[record.header_bytes..]));
        const sent = try self.server.emitFlight(&self.scratch, &self.output);
        try testing.expectEqual(Phase.client_hello, self.server.phase);
        const hrr_bytes = record.header_bytes + std.mem.readInt(u16, sent[3..5], .big);
        self.transcript.update(sent[record.header_bytes..hrr_bytes]);
        return sent;
    }

    /// Send ClientHello2 in two records; returns the handshake message.
    fn second(self: *TestRetry, session_id: []const u8, cipher: u16, groups: []const u16, shares: []const [3]u16, share: []const u8) ![]const u8 {
        const body = hello.testHelloWith(&self.body, session_id, cipher, groups, shares);
        @memcpy(@constCast(body[body.len - share.len ..]), share);
        const whole = testHandshakeRecord(&self.wire, body);
        const message = whole[record.header_bytes..];
        var split: [1024]u8 = undefined;
        split[0..5].* = .{ 22, 3, 3, 0, 10 };
        @memcpy(split[5..15], message[0..10]);
        try std.testing.expectEqual(FrameRead{ .consumed = 15 }, try self.server.receive(split[0..15]));
        const rest = message.len - 10;
        split[0..5].* = .{ 22, 3, 3, @intCast(rest >> 8), @intCast(rest & 0xff) };
        @memcpy(split[5..][0..rest], message[10..]);
        _ = try self.server.receive(split[0 .. 5 + rest]);
        return message;
    }
};

fn expectHelloRetry(sent: []const u8, session_id: []const u8, group: hello.Group) !void {
    const testing = std.testing;
    const body_bytes = hello_retry_body_bytes + session_id.len;
    try testing.expectEqualSlices(u8, &.{ 22, 3, 3, 0, @intCast(4 + body_bytes), 2, 0, 0, @intCast(body_bytes), 3, 3 }, sent[0..11]);
    try testing.expectEqualSlices(u8, &hello_retry_random, sent[11..43]);
    try testing.expectEqual(@as(u8, @intCast(session_id.len)), sent[43]);
    try testing.expectEqualSlices(u8, session_id, sent[44..][0..session_id.len]);
    const tail = sent[44 + session_id.len ..];
    const id = @intFromEnum(group);
    try testing.expectEqualSlices(u8, &.{ 0x13, 0x01, 0, 0, 12, 0, 51, 0, 2, @intCast(id >> 8), @intCast(id & 0xff), 0, 43, 0, 2, 3, 4 }, tail[0..17]);
    if (session_id.len != 0)
        try testing.expectEqualSlices(u8, &compatibility_ccs, tail[17..])
    else
        try testing.expectEqual(@as(usize, 17), tail.len);
}

test "HelloRetryRequest for X25519: message_hash transcript, CCS once, Finished completes" {
    const testing = std.testing;
    var t: TestRetry = .{ .identity = undefined };
    try t.init();
    const session = [_]u8{0xAB} ** 32;
    // OpenSSL with -groups P-384:X25519 sends a share only for P-384.
    const sent = try t.retry(&session, &.{ 0x0018, 0x001d }, &.{.{ 0x0018, 97, 4 }});
    try expectHelloRetry(sent, &session, .x25519);
    // The middlebox-compatible ChangeCipherSpec from the client before ClientHello2.
    var compat = compatibility_ccs;
    try testing.expectEqual(FrameRead{ .consumed = compat.len }, try t.server.receive(&compat));
    try testing.expectEqual(Phase.client_hello, t.server.phase);
    const private: [32]u8 = @splat(0x31);
    const public = x25519.publicKey(&private);
    const message = try t.second(&session, suite, &.{ 0x0018, 0x001d }, &.{.{ 0x001d, 32, 5 }}, &public);
    try testing.expectEqual(Phase.server_flight, t.server.phase);
    t.transcript.update(message);

    const flight = try t.server.emitFlight(&t.scratch, &t.output);
    try testing.expectEqual(Phase.client_finished, t.server.phase);
    const hello_bytes = record.header_bytes + std.mem.readInt(u16, flight[3..5], .big);
    const server_hello = flight[record.header_bytes..hello_bytes];
    try testing.expect(!std.mem.eql(u8, server_hello[6..38], &hello_retry_random));
    try testing.expectEqualSlices(u8, &.{ 0, 0x1d, 0, 32 }, server_hello[80..84]);
    // No second compatibility CCS: the encrypted flight follows directly.
    try testing.expectEqual(@as(u8, 23), flight[hello_bytes]);
    t.transcript.update(server_hello);
    const shared = x25519.sharedSecret(&private, server_hello[84..116]);
    var schedule = key_schedule.init(null);
    var client_secret: [32]u8 = undefined;
    var server_secret: [32]u8 = undefined;
    const hash = digest(t.transcript);
    schedule.deriveHandshakeSecrets(&shared, &hash, &client_secret, &server_secret);
    var server_keys = try record.keysForSuite(suite, &server_secret);
    var protected: [8192]u8 = undefined;
    const encrypted = flight[hello_bytes..];
    @memcpy(protected[0..encrypted.len], encrypted);
    const opened = try server_keys.openProtected(protected[0..encrypted.len]);
    try testing.expectEqual(record.ContentType.handshake, opened.content_type);
    try testing.expectEqual(@as(u8, 8), opened.content[0]);
    t.transcript.update(opened.content);

    const finished_hash = digest(t.transcript);
    const verify = key_schedule.computeFinished(&client_secret, &finished_hash);
    var wire: [finished_bytes + record_overhead]u8 = @splat(0);
    wire[record.header_bytes..][0..4].* = .{ 20, 0, 0, verify_bytes };
    @memcpy(wire[record.header_bytes + 4 ..][0..verify_bytes], &verify);
    var client_keys = try record.keysForSuite(suite, &client_secret);
    const sealed = try client_keys.sealProtected(&wire, .handshake, finished_bytes, 0);
    _ = try t.server.receive(wire[0..sealed.len]);
    try testing.expectEqual(Phase.established, t.server.phase);
    var keys = try t.server.takeApplication();
    keys.close();
}

test "HelloRetryRequest for P-256 without a session id sends no CCS" {
    const testing = std.testing;
    var t: TestRetry = .{ .identity = undefined };
    try t.init();
    // OpenSSL with -groups P-384:P-256.
    const sent = try t.retry("", &.{ 0x0018, 0x0017 }, &.{.{ 0x0018, 97, 4 }});
    try expectHelloRetry(sent, "", .secp256r1);
    const scalar = P256.scalar.reduce48(@as([48]u8, @splat(0x17)), .big);
    const public = (try P256.basePoint.mul(scalar, .big)).toUncompressedSec1();
    const message = try t.second("", suite, &.{ 0x0018, 0x0017 }, &.{.{ 0x0017, 65, 9 }}, &public);
    try testing.expectEqual(Phase.server_flight, t.server.phase);
    t.transcript.update(message);
    const flight = try t.server.emitFlight(&t.scratch, &t.output);
    const hello_bytes = record.header_bytes + std.mem.readInt(u16, flight[3..5], .big);
    const server_hello = flight[record.header_bytes..hello_bytes];
    try testing.expectEqualSlices(u8, &.{ 0, 0x17, 0, 65 }, server_hello[48..52]);
    try testing.expectEqual(@as(u8, 23), flight[hello_bytes]);
    const peer = try P256.fromSec1(server_hello[52..117]);
    const shared = (try peer.mul(scalar, .big)).affineCoordinates().x.toBytes(.big);
    t.transcript.update(server_hello);
    var schedule = key_schedule.init(null);
    var client_secret: [32]u8 = undefined;
    var server_secret: [32]u8 = undefined;
    const hash = digest(t.transcript);
    schedule.deriveHandshakeSecrets(&shared, &hash, &client_secret, &server_secret);
    var server_keys = try record.keysForSuite(suite, &server_secret);
    var protected: [8192]u8 = undefined;
    const encrypted = flight[hello_bytes..];
    @memcpy(protected[0..encrypted.len], encrypted);
    const opened = try server_keys.openProtected(protected[0..encrypted.len]);
    try testing.expectEqual(@as(u8, 8), opened.content[0]);
}

test "a second ClientHello must answer the HelloRetryRequest exactly" {
    const testing = std.testing;
    const session = [_]u8{0x5A} ** 8;
    const x_share: [32]u8 = @splat(0x44);
    const Case = struct { session: []const u8, cipher: u16, groups: []const u16, shares: []const [3]u16, share: []const u8, err: anyerror };
    const cases = [_]Case{
        // The other supported group instead of the requested X25519.
        .{ .session = &session, .cipher = suite, .groups = &.{ 0x0017, 0x001d }, .shares = &.{.{ 0x0017, 65, 9 }}, .share = "", .err = error.IllegalParameter },
        // Two shares, one of them for the requested group.
        .{ .session = &session, .cipher = suite, .groups = &.{ 0x0018, 0x001d }, .shares = &.{ .{ 0x0018, 97, 4 }, .{ 0x001d, 32, 5 } }, .share = &x_share, .err = error.IllegalParameter },
        // Still no usable share: never a second HelloRetryRequest.
        .{ .session = &session, .cipher = suite, .groups = &.{ 0x0018, 0x001d }, .shares = &.{.{ 0x0018, 97, 4 }}, .share = "", .err = error.IllegalParameter },
        // AES-128-GCM (the suite of the HRR) no longer offered.
        .{ .session = &session, .cipher = 0x1302, .groups = &.{ 0x0018, 0x001d }, .shares = &.{.{ 0x001d, 32, 5 }}, .share = &x_share, .err = error.NoCommonCipher },
        // A changed legacy_session_id.
        .{ .session = session[0..4], .cipher = suite, .groups = &.{ 0x0018, 0x001d }, .shares = &.{.{ 0x001d, 32, 5 }}, .share = &x_share, .err = error.IllegalParameter },
    };
    for (cases) |case| {
        var t: TestRetry = .{ .identity = undefined };
        try t.init();
        _ = try t.retry(&session, &.{ 0x0018, 0x001d }, &.{.{ 0x0018, 97, 4 }});
        try testing.expectError(case.err, t.second(case.session, case.cipher, case.groups, case.shares, case.share));
        try testing.expectEqual(Phase.failed, t.server.phase);
        try testing.expect(t.server.retry_transcript == null);
    }
    // One ChangeCipherSpec before ClientHello2 is accepted, a second is refused.
    var t: TestRetry = .{ .identity = undefined };
    try t.init();
    _ = try t.retry(&session, &.{ 0x0018, 0x001d }, &.{.{ 0x0018, 97, 4 }});
    var compat = compatibility_ccs;
    _ = try t.server.receive(&compat);
    var again = compatibility_ccs;
    try testing.expectError(error.UnexpectedMessage, t.server.receive(&again));
    // No HelloRetryRequest at all without a supported group listed.
    var u: TestRetry = .{ .identity = undefined };
    try u.init();
    const first = testHandshakeRecord(&u.wire, hello.testHelloWith(&u.body, "", suite, &.{0x0018}, &.{.{ 0x0018, 97, 4 }}));
    try testing.expectError(error.NoUsableKeyShare, u.server.receive(first));
}
