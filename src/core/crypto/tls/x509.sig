// X.509 v3 certificate parser (RFC 5280) — pure Sig, no allocator.
// Layer 1: crypto (internal to the tls_client directory module).
//
// Parses a DER Certificate into a `Cert` whose fields are slices INTO the
// source DER (nothing copied). Extracts exactly what chain validation needs:
//   • tbs_raw          — the exact TBSCertificate DER (what the signature covers)
//   • signature_alg    — algorithm OID of the outer signature
//   • signature        — the signature bits
//   • issuer_raw / subject_raw — the RDNSequence DER (compared for chain links)
//   • not_before / not_after   — validity as Unix seconds
//   • SPKI             — subject public key (RSA n/e or EC point) + its algorithm
//   • SAN dNSNames and iPAddresses — for hostname verification
//   • basicConstraints — is_ca + path_len (for intermediate/root checks)
//   • keyUsage / extKeyUsage — keyCertSign on issuers, serverAuth on the leaf
//   • nameConstraints  — the raw NameConstraints DER (checked by x509_verify)
//   • unknown_critical — a critical extension this parser does not understand
//                        (path validation MUST then reject the certificate)
//
//   Certificate ::= SEQUENCE {
//     tbsCertificate       TBSCertificate,
//     signatureAlgorithm   AlgorithmIdentifier,
//     signatureValue       BIT STRING }
//   TBSCertificate ::= SEQUENCE {
//     [0] version, serialNumber, signature (algid), issuer, validity,
//     subject, subjectPublicKeyInfo, ...optional..., [3] extensions }

const asn1 = @import("asn1.sig");
const endpoint_sha2 = @import("std").crypto.hash.sha2;

pub const Error = asn1.Error || error{
    Malformed,
    UnsupportedKey,
    UnsupportedSigAlg,
    TooManyNames,
};

pub const MAX_SAN_NAMES: usize = 24;
pub const MAX_NAME_LEN: usize = 256;

/// Public-key algorithm of the certificate's subject key.
pub const KeyAlg = enum { rsa, ecdsa_p256, ecdsa_p384, unsupported };

/// Signature algorithm of the outer certificate signature.
pub const SigAlg = enum {
    rsa_pkcs1_sha256,
    rsa_pkcs1_sha384,
    rsa_pkcs1_sha512,
    ecdsa_sha256,
    ecdsa_sha384,
    unsupported,
};

pub const Cert = struct {
    /// Exact DER of TBSCertificate (tag+len+value) — the bytes the signature signs.
    tbs_raw: []const u8 = &.{},
    sig_alg: SigAlg = .unsupported,
    signature: []const u8 = &.{},

    issuer_raw: []const u8 = &.{}, // RDNSequence DER
    subject_raw: []const u8 = &.{},

    not_before: i64 = 0, // Unix seconds
    not_after: i64 = 0,

    key_alg: KeyAlg = .unsupported,
    // For RSA:
    rsa_modulus: []const u8 = &.{}, // big-endian, sign pad stripped
    rsa_exponent: []const u8 = &.{},
    // For ECDSA: the uncompressed point (0x04 || X || Y) from the SPKI BIT STRING.
    ec_point: []const u8 = &.{},

    is_ca: bool = false,
    has_basic_constraints: bool = false,
    /// basicConstraints pathLenConstraint (null = absent, no limit).
    path_len: ?u8 = null,

    /// keyUsage bits as they appear in the BIT STRING, bit 0 (digitalSignature)
    /// first: KU_KEY_CERT_SIGN etc. Only meaningful when has_key_usage.
    key_usage: u16 = 0,
    has_key_usage: bool = false,

    /// extendedKeyUsage: present at all, and which purposes it lists.
    has_eku: bool = false,
    eku_server_auth: bool = false,
    eku_any: bool = false,

    /// NameConstraints value DER (SEQUENCE { [0] permitted, [1] excluded }),
    /// empty when the extension is absent.
    name_constraints: []const u8 = &.{},

    /// A critical extension we do not process was present (RFC 5280 §4.2:
    /// such a certificate MUST be rejected). Also set when a critical
    /// extension we do understand could not be decoded.
    unknown_critical: bool = false,

    // SAN dNSNames (each a slice into the DER).
    san: [MAX_SAN_NAMES][]const u8 = [_][]const u8{&.{}} ** MAX_SAN_NAMES,
    san_count: usize = 0,
    /// The whole SubjectAltName extension (GeneralNames DER): hostnames are
    /// matched against all of it, however many names a certificate lists
    /// (CDN certificates carry dozens; `san` keeps only the first few).
    san_raw: []const u8 = &.{},
};

// ── OIDs (DER content bytes, i.e. the V of the OID TLV) ─────────────────
const OID_RSA_ENCRYPTION = [_]u8{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01 };
const OID_EC_PUBLIC_KEY = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
const OID_P256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
const OID_P384 = [_]u8{ 0x2b, 0x81, 0x04, 0x00, 0x22 };
const OID_SHA256_RSA = [_]u8{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b };
const OID_SHA384_RSA = [_]u8{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0c };
const OID_SHA512_RSA = [_]u8{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0d };
const OID_ECDSA_SHA256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
const OID_ECDSA_SHA384 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03 };
const OID_BASIC_CONSTRAINTS = [_]u8{ 0x55, 0x1d, 0x13 };
const OID_SAN = [_]u8{ 0x55, 0x1d, 0x11 };
const OID_KEY_USAGE = [_]u8{ 0x55, 0x1d, 0x0f };
const OID_EXT_KEY_USAGE = [_]u8{ 0x55, 0x1d, 0x25 };
const OID_NAME_CONSTRAINTS = [_]u8{ 0x55, 0x1d, 0x1e };
// Extensions that may legitimately be critical and need no action from a TLS
// client without policy processing: subjectKeyIdentifier, authorityKeyIdentifier,
// certificatePolicies, policyConstraints, inhibitAnyPolicy. (Policy checks are
// not part of the web PKI's TLS-server profile; browsers ignore them too.)
const OID_SKI = [_]u8{ 0x55, 0x1d, 0x0e };
const OID_AKI = [_]u8{ 0x55, 0x1d, 0x23 };
const OID_CERT_POLICIES = [_]u8{ 0x55, 0x1d, 0x20 };
const OID_POLICY_CONSTRAINTS = [_]u8{ 0x55, 0x1d, 0x24 };
const OID_INHIBIT_ANY_POLICY = [_]u8{ 0x55, 0x1d, 0x36 };
// extKeyUsage purposes.
const OID_KP_SERVER_AUTH = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
const OID_ANY_EKU = [_]u8{ 0x55, 0x1d, 0x25, 0x00 };

/// keyUsage bit numbers (RFC 5280 §4.2.1.3) as masks over Cert.key_usage.
pub const KU_DIGITAL_SIGNATURE: u16 = 1 << 0;
pub const KU_KEY_CERT_SIGN: u16 = 1 << 5;
pub const KU_CRL_SIGN: u16 = 1 << 6;

fn sigAlgFromOid(el: asn1.Element) SigAlg {
    if (asn1.oidEquals(el, &OID_SHA256_RSA)) return .rsa_pkcs1_sha256;
    if (asn1.oidEquals(el, &OID_SHA384_RSA)) return .rsa_pkcs1_sha384;
    if (asn1.oidEquals(el, &OID_SHA512_RSA)) return .rsa_pkcs1_sha512;
    if (asn1.oidEquals(el, &OID_ECDSA_SHA256)) return .ecdsa_sha256;
    if (asn1.oidEquals(el, &OID_ECDSA_SHA384)) return .ecdsa_sha384;
    return .unsupported;
}

/// Hash the exact certificate DER using its signature hash for RFC 5929.
pub fn serverEndpointDigest(der: []const u8, out: *[64]u8) Error![]const u8 {
    var cursor = asn1.Cursor.init(der);
    if ((try cursor.expect(asn1.TAG_SEQUENCE)).raw.len != der.len) return error.Malformed;
    const cert = try parse(der);
    switch (cert.sig_alg) {
        .rsa_pkcs1_sha256, .ecdsa_sha256 => {
            endpoint_sha2.Sha256.hash(der, out[0..32], .{});
            return out[0..32];
        },
        .rsa_pkcs1_sha384, .ecdsa_sha384 => {
            endpoint_sha2.Sha384.hash(der, out[0..48], .{});
            return out[0..48];
        },
        .rsa_pkcs1_sha512 => {
            endpoint_sha2.Sha512.hash(der, out, .{});
            return out;
        },
        .unsupported => return error.UnsupportedSigAlg,
    }
}

/// Parse a DER-encoded certificate.
pub fn parse(der: []const u8) Error!Cert {
    var cert = Cert{};
    var top = asn1.Cursor.init(der);
    const cert_seq = try top.expect(asn1.TAG_SEQUENCE);
    var c = asn1.intoSequence(cert_seq);

    // tbsCertificate — keep its exact raw bytes for signature verification.
    const tbs = try c.expect(asn1.TAG_SEQUENCE);
    cert.tbs_raw = tbs.raw;

    // signatureAlgorithm
    const sig_alg_seq = try c.expect(asn1.TAG_SEQUENCE);
    var sa = asn1.intoSequence(sig_alg_seq);
    const sa_oid = try sa.expect(asn1.TAG_OID);
    cert.sig_alg = sigAlgFromOid(sa_oid);

    // signatureValue (BIT STRING)
    const sig_bits = try c.expect(asn1.TAG_BIT_STRING);
    cert.signature = try asn1.bitStringBytes(sig_bits);

    // ── Parse TBSCertificate ──
    try parseTbs(tbs, &cert);
    return cert;
}

fn parseTbs(tbs: asn1.Element, cert: *Cert) Error!void {
    var t = asn1.intoSequence(tbs);

    // Optional [0] EXPLICIT version. If present (tag 0xA0), skip it.
    if (t.peekTag()) |tag| {
        if (tag == asn1.contextConstructed(0)) {
            _ = try t.next();
        }
    }

    _ = try t.expect(asn1.TAG_INTEGER); // serialNumber

    _ = try t.expect(asn1.TAG_SEQUENCE); // signature (inner AlgorithmIdentifier)

    // issuer
    const issuer = try t.expect(asn1.TAG_SEQUENCE);
    cert.issuer_raw = issuer.raw;

    // validity: SEQUENCE { notBefore Time, notAfter Time }
    const validity = try t.expect(asn1.TAG_SEQUENCE);
    var v = asn1.intoSequence(validity);
    const nb = try v.next();
    const na = try v.next();
    cert.not_before = try parseTime(nb);
    cert.not_after = try parseTime(na);

    // subject
    const subject = try t.expect(asn1.TAG_SEQUENCE);
    cert.subject_raw = subject.raw;

    // subjectPublicKeyInfo
    const spki = try t.expect(asn1.TAG_SEQUENCE);
    try parseSpki(spki, cert);

    // Optional [1] issuerUniqueID, [2] subjectUniqueID, [3] extensions.
    while (!t.atEnd()) {
        const el = try t.next();
        if (el.tag == asn1.contextConstructed(3)) {
            try parseExtensions(el, cert);
        }
    }
}

fn parseSpki(spki: asn1.Element, cert: *Cert) Error!void {
    var s = asn1.intoSequence(spki);
    // algorithm ::= SEQUENCE { OID, params }
    const alg = try s.expect(asn1.TAG_SEQUENCE);
    var a = asn1.intoSequence(alg);
    const alg_oid = try a.expect(asn1.TAG_OID);
    // subjectPublicKey BIT STRING
    const key_bits_el = try s.expect(asn1.TAG_BIT_STRING);
    const key_bits = try asn1.bitStringBytes(key_bits_el);

    if (asn1.oidEquals(alg_oid, &OID_RSA_ENCRYPTION)) {
        cert.key_alg = .rsa;
        // RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }
        var k = asn1.Cursor.init(key_bits);
        const rsa_seq = try k.expect(asn1.TAG_SEQUENCE);
        var rk = asn1.intoSequence(rsa_seq);
        const mod = try rk.expect(asn1.TAG_INTEGER);
        const exp = try rk.expect(asn1.TAG_INTEGER);
        cert.rsa_modulus = try asn1.integerBytes(mod);
        cert.rsa_exponent = try asn1.integerBytes(exp);
    } else if (asn1.oidEquals(alg_oid, &OID_EC_PUBLIC_KEY)) {
        // The named curve is the algorithm parameter (next element in `a`).
        const curve = a.next() catch return Error.UnsupportedKey;
        if (asn1.oidEquals(curve, &OID_P256)) {
            cert.key_alg = .ecdsa_p256;
        } else if (asn1.oidEquals(curve, &OID_P384)) {
            cert.key_alg = .ecdsa_p384;
        } else {
            cert.key_alg = .unsupported;
        }
        cert.ec_point = key_bits; // uncompressed 0x04 || X || Y
    } else {
        cert.key_alg = .unsupported;
    }
}

fn parseExtensions(ext_wrap: asn1.Element, cert: *Cert) Error!void {
    // [3] EXPLICIT SEQUENCE OF Extension
    var w = asn1.intoSequence(ext_wrap);
    const seq = try w.expect(asn1.TAG_SEQUENCE);
    var exts = asn1.intoSequence(seq);
    while (!exts.atEnd()) {
        const ext = try exts.expect(asn1.TAG_SEQUENCE);
        var e = asn1.intoSequence(ext);
        const oid = try e.expect(asn1.TAG_OID);
        // Optional critical BOOLEAN (DEFAULT FALSE), then the OCTET STRING value.
        var critical = false;
        var val_el = try e.next();
        if (val_el.tag == asn1.TAG_BOOLEAN) {
            critical = val_el.data.len == 1 and val_el.data[0] != 0;
            val_el = try e.next();
        }
        if (val_el.tag != asn1.TAG_OCTET_STRING) {
            if (critical) cert.unknown_critical = true;
            continue;
        }

        // Parsing stays lenient (the trust store must keep loading); a
        // critical extension we cannot decode is flagged for the verifier.
        if (asn1.oidEquals(oid, &OID_BASIC_CONSTRAINTS)) {
            parseBasicConstraints(val_el.data, cert) catch {
                if (critical) cert.unknown_critical = true;
            };
        } else if (asn1.oidEquals(oid, &OID_SAN)) {
            try parseSan(val_el.data, cert);
        } else if (asn1.oidEquals(oid, &OID_KEY_USAGE)) {
            parseKeyUsage(val_el.data, cert) catch {
                if (critical) cert.unknown_critical = true;
            };
        } else if (asn1.oidEquals(oid, &OID_EXT_KEY_USAGE)) {
            parseExtKeyUsage(val_el.data, cert) catch {
                if (critical) cert.unknown_critical = true;
            };
        } else if (asn1.oidEquals(oid, &OID_NAME_CONSTRAINTS)) {
            cert.name_constraints = val_el.data;
        } else if (critical and !(asn1.oidEquals(oid, &OID_SKI) or
            asn1.oidEquals(oid, &OID_AKI) or
            asn1.oidEquals(oid, &OID_CERT_POLICIES) or
            asn1.oidEquals(oid, &OID_POLICY_CONSTRAINTS) or
            asn1.oidEquals(oid, &OID_INHIBIT_ANY_POLICY)))
        {
            cert.unknown_critical = true;
        }
    }
}

fn parseBasicConstraints(inner: []const u8, cert: *Cert) Error!void {
    cert.has_basic_constraints = true;
    // BasicConstraints ::= SEQUENCE { cA BOOLEAN DEFAULT FALSE, pathLen INTEGER OPTIONAL }
    var c = asn1.Cursor.init(inner);
    const seq = try c.expect(asn1.TAG_SEQUENCE);
    var b = asn1.intoSequence(seq);
    if (b.peekTag()) |tag| {
        if (tag == asn1.TAG_BOOLEAN) {
            const boolean = try b.next();
            if (boolean.data.len == 1 and boolean.data[0] != 0) cert.is_ca = true;
        }
    }
    if (b.peekTag()) |tag| {
        if (tag == asn1.TAG_INTEGER) {
            const v = try asn1.integerAsU64(try b.next());
            cert.path_len = @intCast(@min(v, 255));
        }
    }
}

fn parseKeyUsage(inner: []const u8, cert: *Cert) Error!void {
    // KeyUsage ::= BIT STRING; bit 0 is the MSB of the first content octet.
    var c = asn1.Cursor.init(inner);
    const bits = try asn1.bitStringBytes(try c.expect(asn1.TAG_BIT_STRING));
    var ku: u16 = 0;
    var i: usize = 0;
    while (i < 9) : (i += 1) {
        const byte = i / 8;
        if (byte >= bits.len) break;
        const shift: u3 = @intCast(7 - (i % 8));
        if ((bits[byte] >> shift) & 1 != 0) ku |= @as(u16, 1) << @intCast(i);
    }
    cert.key_usage = ku;
    cert.has_key_usage = true;
}

fn parseExtKeyUsage(inner: []const u8, cert: *Cert) Error!void {
    // ExtKeyUsageSyntax ::= SEQUENCE SIZE (1..MAX) OF KeyPurposeId (OID)
    var c = asn1.Cursor.init(inner);
    const seq = try c.expect(asn1.TAG_SEQUENCE);
    var k = asn1.intoSequence(seq);
    cert.has_eku = true;
    while (!k.atEnd()) {
        const oid = try k.expect(asn1.TAG_OID);
        if (asn1.oidEquals(oid, &OID_KP_SERVER_AUTH)) cert.eku_server_auth = true;
        if (asn1.oidEquals(oid, &OID_ANY_EKU)) cert.eku_any = true;
    }
}

fn parseSan(inner: []const u8, cert: *Cert) Error!void {
    // GeneralNames ::= SEQUENCE OF GeneralName; dNSName is [2] IA5String (0x82).
    var c = asn1.Cursor.init(inner);
    const seq = try c.expect(asn1.TAG_SEQUENCE);
    cert.san_raw = inner;
    var g = asn1.intoSequence(seq);
    while (!g.atEnd()) {
        const name = try g.next();
        if (name.tag == asn1.contextPrimitive(2)) { // dNSName
            if (cert.san_count < MAX_SAN_NAMES) {
                cert.san[cert.san_count] = name.data;
                cert.san_count += 1;
            }
        }
    }
}

/// Parse an X.509 Time (UTCTime "YYMMDDHHMMSSZ" or GeneralizedTime
/// "YYYYMMDDHHMMSSZ") into Unix seconds (UTC).
fn parseTime(el: asn1.Element) Error!i64 {
    const s = el.data;
    var year: i64 = 0;
    var rest: []const u8 = undefined;
    if (el.tag == asn1.TAG_UTC_TIME) {
        if (s.len < 13) return Error.Malformed;
        const yy = try dd(s[0..2]);
        // RFC 5280: YY >= 50 => 19YY, else 20YY.
        year = if (yy >= 50) 1900 + yy else 2000 + yy;
        rest = s[2..];
    } else if (el.tag == asn1.TAG_GENERALIZED_TIME) {
        if (s.len < 15) return Error.Malformed;
        year = (try dd(s[0..2])) * 100 + (try dd(s[2..4]));
        rest = s[4..];
    } else return Error.Malformed;

    const mon = try dd(rest[0..2]);
    const day = try dd(rest[2..4]);
    const hour = try dd(rest[4..6]);
    const min = try dd(rest[6..8]);
    const sec = try dd(rest[8..10]);
    return toUnix(year, mon, day, hour, min, sec);
}

fn dd(b: []const u8) Error!i64 {
    if (b.len < 2 or b[0] < '0' or b[0] > '9' or b[1] < '0' or b[1] > '9') return Error.Malformed;
    return @as(i64, b[0] - '0') * 10 + @as(i64, b[1] - '0');
}

/// Days-from-civil (Howard Hinnant) → Unix seconds. Valid for the Gregorian range.
fn toUnix(y: i64, m: i64, d: i64, hh: i64, mm: i64, ss: i64) i64 {
    const yy = if (m <= 2) y - 1 else y;
    const era = @divTrunc(if (yy >= 0) yy else yy - 399, 400);
    const yoe = yy - era * 400;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = @divTrunc(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + hh * 3600 + mm * 60 + ss;
}

/// Case-insensitive hostname match against a SAN entry, supporting a single
/// leftmost "*." wildcard (RFC 6125). `pattern` is a SAN dNSName.
pub fn hostnameMatches(pattern: []const u8, host: []const u8) bool {
    if (pattern.len >= 2 and pattern[0] == '*' and pattern[1] == '.') {
        // Wildcard matches exactly one leftmost label of host.
        const suffix = pattern[1..]; // ".example.com"
        // host must have a label before the suffix and end with the suffix.
        const dot = indexOfByte(host, '.') orelse return false;
        const host_rest = host[dot..];
        return eqlIgnoreCase(host_rest, suffix);
    }
    return eqlIgnoreCase(pattern, host);
}

/// Does the certificate name `host`? A DNS name matches a SAN dNSName; an
/// IPv4 or IPv6 address literal matches a SAN iPAddress of the same bytes
/// (RFC 6125 §6.2.1, RFC 5280 §4.2.1.6) and never a dNSName.
pub fn certMatchesHost(cert: *const Cert, host: []const u8) bool {
    var ipb: [16]u8 = undefined;
    if (ipAddressBytes(host, &ipb)) |ip| {
        if (cert.san_raw.len == 0) return false;
        var c = asn1.Cursor.init(cert.san_raw);
        const seq = c.expect(asn1.TAG_SEQUENCE) catch return false;
        var g = asn1.intoSequence(seq);
        while (!g.atEnd()) {
            const name = g.next() catch return false;
            if (name.tag == asn1.contextPrimitive(7) and bytesEqual(name.data, ip)) return true;
        }
        return false;
    }
    if (cert.san_raw.len > 0) {
        var c = asn1.Cursor.init(cert.san_raw);
        const seq = c.expect(asn1.TAG_SEQUENCE) catch return false;
        var g = asn1.intoSequence(seq);
        while (!g.atEnd()) {
            const name = g.next() catch return false;
            if (name.tag == asn1.contextPrimitive(2) and hostnameMatches(name.data, host)) return true;
        }
        return false;
    }
    var i: usize = 0;
    while (i < cert.san_count) : (i += 1) {
        if (hostnameMatches(cert.san[i], host)) return true;
    }
    return false;
}

/// An IPv4 address literal (four decimal parts) or an IPv6 one (hex groups,
/// one "::" at most): its 4 or 16 bytes, in `out`. Null: not an address.
pub fn ipAddressBytes(s: []const u8, out: *[16]u8) ?[]const u8 {
    if (indexOfByte(s, ':') == null) {
        var parts: usize = 0;
        var v: u32 = 0;
        var digits: usize = 0;
        for (s) |c| {
            if (c >= '0' and c <= '9') {
                v = v * 10 + (c - '0');
                digits += 1;
                if (v > 255 or digits > 3) return null;
            } else if (c == '.' and digits > 0 and parts < 3) {
                out[parts] = @intCast(v);
                parts += 1;
                v = 0;
                digits = 0;
            } else return null;
        }
        if (parts != 3 or digits == 0) return null;
        out[3] = @intCast(v);
        return out[0..4];
    }
    var groups: [8]u16 = undefined;
    var n: usize = 0;
    var gap: ?usize = null;
    var i: usize = 0;
    if (s.len >= 2 and s[0] == ':' and s[1] == ':') {
        gap = 0;
        i = 2;
    }
    while (i < s.len) {
        var g: u32 = 0;
        var k: usize = 0;
        while (i < s.len and k < 4) : (i += 1) {
            const d = hexDigit(s[i]) orelse break;
            g = g * 16 + d;
            k += 1;
        }
        if (k == 0 or n == 8) return null;
        groups[n] = @intCast(g);
        n += 1;
        if (i == s.len) break;
        if (s[i] != ':') return null;
        i += 1;
        if (i < s.len and s[i] == ':') {
            if (gap != null) return null;
            gap = n;
            i += 1;
        } else if (i == s.len) return null;
    }
    if (gap) |at| {
        if (n == 8) return null;
        var full = [_]u16{0} ** 8;
        var j: usize = 0;
        while (j < at) : (j += 1) full[j] = groups[j];
        const tail = n - at;
        j = 0;
        while (j < tail) : (j += 1) full[8 - tail + j] = groups[at + j];
        groups = full;
    } else if (n != 8) return null;
    for (groups, 0..) |g, k| {
        out[2 * k] = @intCast(g >> 8);
        out[2 * k + 1] = @truncate(g);
    }
    return out[0..16];
}

fn hexDigit(c: u8) ?u32 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn bytesEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x != y) return false;
    }
    return true;
}

fn indexOfByte(s: []const u8, b: u8) ?usize {
    for (s, 0..) |c, i| {
        if (c == b) return i;
    }
    return null;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (lower(x) != lower(y)) return false;
    }
    return true;
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// Byte-compare two DER names (issuer/subject) for chain linking.
pub fn namesEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x != y) return false;
    }
    return true;
}

// ── Tests ───────────────────────────────────────────────────────────────

const testing = @import("std").testing;

test "x509: hostname wildcard matching" {
    try testing.expect(hostnameMatches("stream.binance.com", "stream.binance.com"));
    try testing.expect(hostnameMatches("*.binance.com", "stream.binance.com"));
    try testing.expect(!hostnameMatches("*.binance.com", "binance.com")); // needs a label
    try testing.expect(!hostnameMatches("*.binance.com", "a.b.binance.com")); // one label only
    try testing.expect(hostnameMatches("STREAM.BINANCE.COM", "stream.binance.com"));
}

test "x509: IP address literals" {
    var b: [16]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1 }, ipAddressBytes("1.1.1.1", &b).?);
    try testing.expectEqualSlices(u8, &.{ 192, 168, 0, 255 }, ipAddressBytes("192.168.0.255", &b).?);
    const v6 = ipAddressBytes("2606:4700:4700::1111", &b).?;
    try testing.expectEqualSlices(u8, &.{ 0x26, 0x06, 0x47, 0, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11 }, v6);
    try testing.expectEqualSlices(u8, &(.{0} ** 15 ++ .{1}), ipAddressBytes("::1", &b).?);
    try testing.expect(ipAddressBytes("one.one.one.one", &b) == null);
    try testing.expect(ipAddressBytes("1.2.3", &b) == null);
    try testing.expect(ipAddressBytes("1.2.3.4.5", &b) == null);
    try testing.expect(ipAddressBytes("256.1.1.1", &b) == null);
    try testing.expect(ipAddressBytes("1::2::3", &b) == null);
    try testing.expect(ipAddressBytes("1:2:3:4:5:6:7:8:9", &b) == null);
    try testing.expect(ipAddressBytes("", &b) == null);
}

test "x509: an address matches an iPAddress name, never a dNSName" {
    // GeneralNames { dNSName "a.test", dNSName "1.1.1.1", iPAddress 1.0.0.1 }
    const raw = [_]u8{ 0x30, 0x17, 0x82, 0x06, 'a', '.', 't', 'e', 's', 't', 0x82, 0x07, '1', '.', '1', '.', '1', '.', '1', 0x87, 0x04, 1, 0, 0, 1 };
    const cert = Cert{ .san_raw = &raw };
    try testing.expect(certMatchesHost(&cert, "a.test"));
    try testing.expect(certMatchesHost(&cert, "1.0.0.1"));
    try testing.expect(!certMatchesHost(&cert, "1.1.1.1")); // (a dNSName that looks like one)
    try testing.expect(!certMatchesHost(&cert, "::1"));
    const none = Cert{};
    try testing.expect(!certMatchesHost(&none, "1.0.0.1"));
}

test "x509: UTCTime to unix seconds" {
    // "230101000000Z" = 2023-01-01T00:00:00Z = 1672531200.
    const der = [_]u8{ asn1.TAG_UTC_TIME, 13, '2', '3', '0', '1', '0', '1', '0', '0', '0', '0', '0', '0', 'Z' };
    var c = asn1.Cursor.init(&der);
    const el = try c.next();
    try testing.expectEqual(@as(i64, 1672531200), try parseTime(el));
}

test "x509: GeneralizedTime to unix seconds" {
    // "20230101000000Z"
    const der = [_]u8{ asn1.TAG_GENERALIZED_TIME, 15, '2', '0', '2', '3', '0', '1', '0', '1', '0', '0', '0', '0', '0', '0', 'Z' };
    var c = asn1.Cursor.init(&der);
    const el = try c.next();
    try testing.expectEqual(@as(i64, 1672531200), try parseTime(el));
}

test "x509: names equal" {
    const a = [_]u8{ 1, 2, 3 };
    const b = [_]u8{ 1, 2, 3 };
    const d = [_]u8{ 1, 2, 4 };
    try testing.expect(namesEqual(&a, &b));
    try testing.expect(!namesEqual(&a, &d));
}

test "x509: parse a real Binance leaf certificate" {
    const testvec = @import("testvec.sig");
    const cert = try parse(&testvec.binance_leaf_der);

    // RSA-2048 subject key → 256-byte modulus.
    try testing.expectEqual(KeyAlg.rsa, cert.key_alg);
    try testing.expectEqual(@as(usize, 256), cert.rsa_modulus.len);
    try testing.expect(cert.rsa_exponent.len >= 1);

    // SHA-256/RSA signature (Binance leaf).
    try testing.expectEqual(SigAlg.rsa_pkcs1_sha256, cert.sig_alg);

    // Validity parsed and ordered.
    try testing.expect(cert.not_after > cert.not_before);

    // SAN present and matches the wildcard host.
    try testing.expect(cert.san_count >= 1);
    try testing.expect(certMatchesHost(&cert, "stream.binance.com"));
    try testing.expect(certMatchesHost(&cert, "binance.com"));
    try testing.expect(!certMatchesHost(&cert, "evil.com"));

    // The signature bits and TBS were captured.
    try testing.expect(cert.signature.len >= 128);
    try testing.expect(cert.tbs_raw.len > 100);
}

test "x509: TLS endpoint hashes the full DER with the certificate signature hash" {
    const fixture = @import("testvec.sig").binance_leaf_der;
    var output: [64]u8 = undefined;
    const expected = [_]u8{ 0xb4, 0xfc, 0x8d, 0x3d, 0xab, 0xbe, 0x3e, 0x3b, 0xa7, 0x86, 0x50, 0xb8, 0x92, 0x3b, 0x52, 0x62, 0x7c, 0xfe, 0x48, 0xa9, 0x1f, 0x28, 0xf2, 0x45, 0xab, 0xcc, 0xde, 0xf7, 0x68, 0x0c, 0x44, 0xbb };
    try testing.expectEqualSlices(u8, &expected, try serverEndpointDigest(&fixture, &output));
    try testing.expectError(error.Malformed, serverEndpointDigest(&(fixture ++ [_]u8{0}), &output));
}
