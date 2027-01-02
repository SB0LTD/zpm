// TLS 1.3 client (pure Sig) — public entry point for the TLS-over-TCP stack.
// Layer 1: Net/crypto.
//
// This directory module bundles everything a `wss://` client needs:
//   asn1.sig        — DER decoder
//   rsa.sig         — RSA PKCS#1 signature verification (bignum modexp)
//   x509.sig        — X.509 certificate parsing
//   x509_verify.sig — chain building + validation against the CA bundle
//   ca_bundle.sig   — embedded trusted roots
//   sha512.sig      — SHA-384/512 (for SHA-384 cert signatures)
//   tls12.sig       — what TLS 1.2 needs beside it (ClientOptions.tls12)
//   (this file)     — TLS 1.3 record layer + handshake over std.Io.net.Stream
//
// Kept as one build module (relative sibling imports) so the whole stack
// registers once, mirroring how platform/mcp and platform/png are structured.

pub const asn1 = @import("asn1.sig");
pub const rsa = @import("rsa.sig");
pub const x509 = @import("x509.sig");
pub const x509_verify = @import("x509_verify.sig");
pub const ca_bundle = @import("ca_bundle.sig");
pub const sha512 = @import("sha512.sig");
pub const tls = @import("tls.sig");
pub const winsock = @import("winsock.sig");
/// macOS' sockets under Winsock's names; only for programs made for it.
pub const sockets_mac = @import("sockets_mac.sig");
/// The other side, over the caller's buffers. Only a build that uses it needs
/// the module "entropy".
pub const server = @import("server.sig");
/// A made-up authority for tests; trusted nowhere.
pub const test_pki = @import("testvec_pki.sig");

// The main public surface: a TLS 1.3 handshake + Conn for wss://.
pub const handshake = tls.handshake;
// Injectable-trust-store variant + its provider type, for callers that supply
// their own anchors instead of the embedded Mozilla bundle.
pub const handshakeWithRoots = tls.handshakeWithRoots;
// With every option of the client, TLS 1.2 for old servers among them.
pub const handshakeWithOptions = tls.handshakeWithOptions;
pub const RootsFn = tls.RootsFn;
pub const parseRootsDer = tls.parseRootsDer;
pub const Cert = tls.Cert;
pub const Conn = tls.Conn;
pub const Transport = tls.Transport;
// The same handshake without I/O, over caller-owned buffers (SChannel-style
// hosts): Client runs it, Session protects the records after it.
pub const Client = tls.Client;
pub const ClientOptions = tls.ClientOptions;
pub const ChainCheck = tls.ChainCheck;
// Why a certificate chain was refused, with the date it ran out.
pub const CertTrouble = tls.CertTrouble;
pub const CertWhy = tls.CertWhy;
pub const Progress = tls.Progress;
pub const Session = tls.Session;
// Windows and macOS resolve names; native buffered Socket/entropy also support Linux.
// Other hosts inject a Transport. Query availability before opening by name.
pub const native_socket_available = winsock.available;
pub const connectHost = winsock.connectHost;
pub const fillEntropy = winsock.fillEntropy;
pub const Socket = winsock.Socket;

// Re-exports for the rest of the stack are added here as each piece lands.

// ── Tests ───────────────────────────────────────────────────────────────
// Re-run the internal modules' tests through the module entry so a single
// test step covers the whole directory module.

test {
    @import("std").testing.refAllDecls(asn1);
    @import("std").testing.refAllDecls(rsa);
    @import("std").testing.refAllDecls(x509);
    @import("std").testing.refAllDecls(x509_verify);
    @import("std").testing.refAllDecls(ca_bundle);
    @import("std").testing.refAllDecls(sha512);
    @import("std").testing.refAllDecls(tls);
    @import("std").testing.refAllDecls(@import("record.sig"));
    @import("std").testing.refAllDecls(@import("tls12.sig"));
    _ = @import("tls12_test.sig");
    @import("std").testing.refAllDecls(winsock);
}
