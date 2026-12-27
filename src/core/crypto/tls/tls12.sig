// What TLS 1.2 (RFC 5246) needs beside the TLS 1.3 client — pure Sig, no
// allocator. Layer 1: crypto (internal to the tls_client directory module).
//
// The handshake itself is in tls.sig (ClientOptions.tls12 turns it on). Here:
//   • the pseudorandom function (§5) with SHA-256 and SHA-384,
//   • the key block (§6.3) and AEAD records (§6.2.3.3): AES-GCM as in RFC
//     5288/5289, ChaCha20-Poly1305 as in RFC 7905,
//   • the shapes of the messages 1.3 has not, or has otherwise: Certificate,
//     ServerKeyExchange (RFC 8422 §5.4), CertificateRequest,
//   • the server's signature over its key exchange.
//
// Only suites with an ephemeral key exchange and an AEAD are known. No CBC, no
// RSA key exchange, no SHA-1.

const std = @import("std");
const sha256 = @import("sha256");
const hkdf = @import("hkdf");
const gcm = @import("gcm");
const keysched384 = @import("keysched384.sig");
const sha512 = @import("sha512.sig");
const records = @import("record.sig");
const rsa = @import("rsa.sig");
const x509 = @import("x509.sig");
const x509_verify = @import("x509_verify.sig");

/// The kind of key that signs for the server.
pub const Auth = enum { ecdsa, rsa };
pub const Chosen = struct { suite: records.Suite, auth: Auth };

fn entry(id: u16, auth: Auth, aead: records.Aead) Chosen {
    const wide = aead == .aes256_gcm;
    return .{ .auth = auth, .suite = .{
        .id = id,
        .hash = if (wide) .sha384 else .sha256,
        .aead = aead,
        .key_len = if (aead == .aes128_gcm) 16 else 32,
        .hash_len = if (wide) 48 else 32,
    } };
}

/// In the order they are offered (that of the 1.3 suites).
pub const offered = [_]Chosen{
    entry(0xC02C, .ecdsa, .aes256_gcm), // TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384
    entry(0xC030, .rsa, .aes256_gcm), // TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
    entry(0xCCA9, .ecdsa, .chacha20_poly1305), // TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256
    entry(0xCCA8, .rsa, .chacha20_poly1305), // TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256
    entry(0xC02B, .ecdsa, .aes128_gcm), // TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
    entry(0xC02F, .rsa, .aes128_gcm), // TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
};

pub fn byId(id: u16) ?Chosen {
    for (offered) |c| if (c.suite.id == id) return c;
    return null;
}

// ── The pseudorandom function ───────────────────────────────────────────

/// The longest label and seed together: "extended master secret" and 64 bytes.
const max_seed = 128;

/// HMAC with the suite's hash; its length. (HKDF-Extract is HMAC-SHA-256 with
/// the salt as the key; a secret here is never empty.)
fn mac(hash: records.HashId, secret: []const u8, data: []const u8, out: *[48]u8) usize {
    if (hash == .sha384) {
        out.* = keysched384.hmac(secret, data);
        return 48;
    }
    out[0..32].* = hkdf.extract(secret, data);
    return 32;
}

/// PRF(secret, label, seed) = P_hash(secret, label + seed), RFC 5246 §5.
pub fn prf(hash: records.HashId, secret: []const u8, label: []const u8, seed: []const u8, out: []u8) void {
    const tail = label.len + seed.len;
    std.debug.assert(tail <= max_seed);
    // A(i) goes right before label + seed.
    var buf: [48 + max_seed]u8 = undefined;
    @memcpy(buf[48..][0..label.len], label);
    @memcpy(buf[48 + label.len ..][0..seed.len], seed);
    var a: [48]u8 = undefined;
    var n = mac(hash, secret, buf[48..][0..tail], &a);
    var block: [48]u8 = undefined;
    var next: [48]u8 = undefined;
    var done: usize = 0;
    while (done < out.len) {
        @memcpy(buf[48 - n .. 48], a[0..n]);
        n = mac(hash, secret, buf[48 - n .. 48 + tail], &block);
        const take = @min(n, out.len - done);
        @memcpy(out[done..][0..take], block[0..take]);
        done += take;
        n = mac(hash, secret, a[0..n], &next);
        a = next;
    }
    std.crypto.secureZero(u8, &buf);
    std.crypto.secureZero(u8, &a);
    std.crypto.secureZero(u8, &block);
    std.crypto.secureZero(u8, &next);
}

// ── Keys and records ────────────────────────────────────────────────────

pub const Pair = struct { client: records.RecordKeys, server: records.RecordKeys };

/// The write keys and IVs of both sides (§6.3; an AEAD has no MAC keys). The
/// GCM salt is four bytes, the ChaCha20 IV twelve.
pub fn keyPair(suite: records.Suite, master: *const [48]u8, client_random: *const [32]u8, server_random: *const [32]u8) Pair {
    const seed: [64]u8 = server_random.* ++ client_random.*;
    const k = suite.key_len;
    const iv: usize = if (suite.aead == .chacha20_poly1305) 12 else 4;
    var block: [2 * (32 + 12)]u8 = undefined;
    prf(suite.hash, master, "key expansion", &seed, block[0 .. 2 * (k + iv)]);
    const pair: Pair = .{
        .client = oneWay(suite, block[0..k], block[2 * k ..][0..iv]),
        .server = oneWay(suite, block[k..][0..k], block[2 * k + iv ..][0..iv]),
    };
    std.crypto.secureZero(u8, &block);
    return pair;
}

fn oneWay(suite: records.Suite, key: []const u8, iv: []const u8) records.RecordKeys {
    var rk: records.RecordKeys = .{ .aead = suite.aead };
    switch (suite.aead) {
        .aes128_gcm => rk.gcm128 = gcm.Gcm.init(key[0..16]),
        .aes256_gcm => rk.gcm256 = gcm.Gcm256.init(key[0..32]),
        .chacha20_poly1305 => rk.chacha_key = key[0..32].*,
    }
    @memcpy(rk.iv[0..iv.len], iv);
    return rk;
}

/// Where the content of a record begins: after the header, and with AES-GCM
/// after the eight bytes of the nonce that are sent.
pub fn contentAt(aead: records.Aead) usize {
    return records.header_bytes + @as(usize, if (aead == .chacha20_poly1305) 0 else 8);
}

/// The most a record adds to its content.
pub const max_overhead = records.header_bytes + 8 + gcm.TAG_LEN;

/// AES-GCM: the salt and the bytes in the record (RFC 5288 §3). ChaCha20: the
/// IV and the sequence number (RFC 7905 §2), as in TLS 1.3.
fn nonceOf(k: *const records.RecordKeys, sent: []const u8) [12]u8 {
    if (k.aead == .chacha20_poly1305) return k.nonce();
    var n: [12]u8 = undefined;
    n[0..4].* = k.iv[0..4].*;
    n[4..12].* = sent[0..8].*;
    return n;
}

/// seq_num + type + version + length of the content (§6.2.3.3).
fn additional(seq: u64, content_type: u8, len: usize) [13]u8 {
    var a: [13]u8 = undefined;
    std.mem.writeInt(u64, a[0..8], seq, .big);
    a[8..13].* = .{ content_type, 0x03, 0x03, @intCast(len >> 8), @truncate(len) };
    return a;
}

/// Protect `len` bytes already at buf[contentAt(aead)..]; the record is
/// returned from buf[0..]. The sent part of a GCM nonce is the sequence number.
pub fn sealRecord(k: *records.RecordKeys, buf: []u8, content_type: u8, len: usize) records.Error![]const u8 {
    if (len > records.max_plaintext_bytes) return error.RecordOverflow;
    if (k.seq == std.math.maxInt(u64)) return error.KeyUseLimit;
    const at = contentAt(k.aead);
    const total = at + len + gcm.TAG_LEN;
    if (buf.len < total) return error.BufferTooSmall;
    const body = total - records.header_bytes;
    buf[0..5].* = .{ content_type, 0x03, 0x03, @intCast(body >> 8), @truncate(body) };
    if (at != records.header_bytes) std.mem.writeInt(u64, buf[5..13], k.seq, .big);
    const n = nonceOf(k, buf[5..]);
    const aad = additional(k.seq, content_type, len);
    k.seal(&n, buf[at..][0..len], &aad, buf[at + len ..][0..gcm.TAG_LEN]);
    k.seq += 1;
    return buf[0..total];
}

pub const Opened = struct { content_type: u8, content: []u8 };

/// Open one whole record in place.
pub fn openRecord(k: *records.RecordKeys, record: []u8) records.Error!Opened {
    if (record.len < records.header_bytes) return error.BadRecord;
    const body = try records.bodyLength(record[0..5]);
    const at = contentAt(k.aead);
    if (record.len != records.header_bytes + body or record.len < at + gcm.TAG_LEN) return error.BadRecord;
    if (record[1] != 0x03 or record[2] != 0x03) return error.BadRecord;
    if (k.seq == std.math.maxInt(u64)) return error.KeyUseLimit;
    const len = record.len - at - gcm.TAG_LEN;
    if (len > records.max_plaintext_bytes) return error.RecordOverflow;
    const n = nonceOf(k, record[5..]);
    const aad = additional(k.seq, record[0], len);
    const content = record[at..][0..len];
    if (!k.open(&n, content, &aad, record[at + len ..][0..gcm.TAG_LEN])) return error.DecryptFailed;
    k.seq += 1;
    return .{ .content_type = record[0], .content = content };
}

// ── Messages ────────────────────────────────────────────────────────────

fn u24At(b: []const u8) usize {
    return (@as(usize, b[0]) << 16) | (@as(usize, b[1]) << 8) | b[2];
}
fn u16At(b: []const u8) u16 {
    return (@as(u16, b[0]) << 8) | b[1];
}

/// The certificates of a Certificate message (§7.4.2): a list of DER, without
/// the context and the extensions of TLS 1.3.
pub const Certificates = struct {
    rest: []const u8,

    pub fn init(body: []const u8) error{BadRecord}!Certificates {
        if (body.len < 3 or u24At(body) != body.len - 3) return error.BadRecord;
        return .{ .rest = body[3..] };
    }
    pub fn next(self: *Certificates) error{BadRecord}!?[]const u8 {
        if (self.rest.len == 0) return null;
        if (self.rest.len < 3) return error.BadRecord;
        const len = u24At(self.rest);
        if (len == 0 or len > self.rest.len - 3) return error.BadRecord;
        defer self.rest = self.rest[3 + len ..];
        return self.rest[3..][0..len];
    }
};

pub fn certificateDer(body: []const u8, index: usize) ?[]const u8 {
    var list = Certificates.init(body) catch return null;
    var i: usize = 0;
    while (list.next() catch null) |der| : (i += 1) if (i == index) return der;
    return null;
}

/// curve_type, group, length and an uncompressed P-256 point.
pub const max_params = 1 + 2 + 1 + 65;

/// A ServerKeyExchange with a named group (RFC 8422 §5.4).
pub const KeyExchange = struct {
    group: u16,
    point: []const u8,
    /// What is signed, after the two randoms.
    params: []const u8,
    scheme: u16,
    sig: []const u8,

    pub fn parse(body: []const u8) error{ BadRecord, UnsupportedParams }!KeyExchange {
        if (body.len < 4) return error.BadRecord;
        if (body[0] != 3) return error.UnsupportedParams; // named_curve
        const len = 4 + @as(usize, body[3]);
        if (body.len < len + 4) return error.BadRecord;
        if (len > max_params) return error.UnsupportedParams;
        const sig = body[len + 4 ..];
        if (sig.len != u16At(body[len + 2 ..])) return error.BadRecord;
        return .{ .group = u16At(body[1..]), .point = body[4..len], .params = body[0..len], .scheme = u16At(body[len..]), .sig = sig };
    }
};

/// Is this a CertificateRequest (§7.4.4)? What it asks for does not matter:
/// there is no certificate to give.
pub fn requestWhole(body: []const u8) bool {
    if (body.len < 1 or body[0] == 0) return false;
    var at = 1 + @as(usize, body[0]);
    for (0..2) |_| {
        if (body.len < at + 2) return false;
        at += 2 + @as(usize, u16At(body[at..]));
    }
    return body.len == at;
}

/// The server's signature over `signed`, with the key of its certificate. The
/// hash is not tied to the curve, as it is in 1.3; the kind of key is tied to
/// the suite.
pub fn verifySigned(leaf: *const x509.Cert, auth: Auth, scheme: u16, signed: []const u8, sig: []const u8) error{ Unsupported, Invalid }!void {
    switch (scheme) {
        0x0403, 0x0503 => { // ecdsa with SHA-256, SHA-384
            if (auth != .ecdsa) return error.Unsupported;
            if (scheme == 0x0403) {
                const digest = sha256.hash(signed);
                x509_verify.verifyEcdsa(leaf, &digest, sig) catch return error.Invalid;
            } else {
                const digest = sha512.sha384(signed);
                x509_verify.verifyEcdsa(leaf, &digest, sig) catch return error.Invalid;
            }
        },
        0x0804, 0x0805, 0x0806, 0x0401, 0x0501, 0x0601 => { // rsa_pss_rsae, rsa_pkcs1
            if (auth != .rsa) return error.Unsupported;
            if (leaf.key_alg != .rsa) return error.Invalid;
            const pk = rsa.publicKey(leaf.rsa_modulus, leaf.rsa_exponent) catch return error.Invalid;
            const hash: rsa.Hash = switch (scheme) {
                0x0804, 0x0401 => .sha256,
                0x0805, 0x0501 => .sha384,
                else => .sha512,
            };
            const good = if (scheme >= 0x0800) rsa.verifyPss(&pk, hash, signed, sig) else rsa.verifyPkcs1(&pk, hash, signed, sig);
            if (!good) return error.Invalid;
        },
        else => return error.Unsupported,
    }
}
