# Technical Design — Real QUIC/TLS 1.3 Mesh Handshake + On-the-Wire Data Path (M1–M3)

## Overview

This design implements the missing client half of the QUIC/TLS 1.3 handshake in the ZPM transport
stack and wires it end-to-end so two real `conn.Connection`s complete a genuine handshake over
loopback UDP, then move a datagram (gossip) and a reliable stream (checkpoint batch) across the
socket. The hard cryptographic primitives already exist and are tested (X25519, HKDF schedule, AEAD,
header protection, `deriveInitialKeys`, CRYPTO reassembly, packet (de)serialization, recovery,
streams, outbound datagrams, and a complete pure-Sig TLS 1.3 *server* in `tls13.sig`). What is
missing is a TLS 1.3 *client* leg, a client-initiation path in `conn.tick()`, a platform-independent
way to install the TLS-derived QUIC keys, an inbound datagram delivery buffer, and real on-the-wire
mesh tests. The work is additive and reuses every existing primitive.

The architecture is **locked** to the pure-Sig `tls13.sig` engine for *both* client and server on the
mesh path (SChannel is not used for the mesh). This is deterministic, loopback-testable in a single
process, requires no server-certificate PKI, and eliminates the Windows-only dead key-sync branch.
The technology stack is: Sig 0.6.3 (zig 0.17.0) source, `std.crypto` primitives (X25519, HKDF-SHA256,
HMAC-SHA256, AES-128-GCM, Ed25519, ECDSA-P256), the existing `conn`/`packet`/`crypto`/`crypto_stream`/
`recovery`/`streams`/`datagram`/`udp`/`telemetry`/`tls13` transport modules, and the `sig build test`
entry point via `build.sig` `addModule`/`wire`/`addTest`. All code remains caller-owned-buffer,
allocator-free, and integer-only in the handshake path, matching the existing server engine.

The milestones are gated objectively: M1 — both peers reach `ConnState.connected` with matching 1-RTT
keys and exchanged transport params via honest alternating `tick()`; M2 — a 184-byte gossip datagram
is received by the peer after crossing the UDP socket (asserted via the inbound queue / telemetry
counters); M3 — a ~10,016-byte checkpoint batch reassembles byte-identically on the peer after
traversing the socket. M4 (cross-device) and any public-network path are out of scope.

## Grounding — current source state (verified on `feat/distributed-mmorpg-infra`)

All line references below were read directly from source during design, not from the earlier
investigation snapshot (assumption A1 — line numbers may drift; implementers locate by symbol).

- `src/transport/tls13.sig` — `Tls13Engine` is a server-only engine. `HandshakeState` enum
  (`idle, wait_client_hello, wait_client_finished, connected, failed`); `initServer()`;
  `processMessage()` dispatches only `wait_client_hello`/`wait_client_finished`;
  `handleClientHello` → `buildServerFlight` → `writeServerHello`/`writeEncryptedExtensions`/
  `writeCertificate`/`writeCertificateVerify`/`writeFinished`; `deriveHandshakeSecrets`/
  `deriveApplicationSecrets` (real HKDF schedule using `self.transcript.peek()`);
  `handleClientFinished`. Helpers `hkdfExpandLabel`, `deriveQuicKeysFromSecret`,
  `readU16/readU24/writeU16/writeU24`, `constTimeEql` are file-local. Extension type constants and
  `NamedGroup.x25519`, `SigScheme.ecdsa_secp256r1_sha256`, `TLS_AES_128_GCM_SHA256`,
  `ExtType.quic_transport_params = 57 (0x39)` all present. **No `initClient`, no
  `handleServerHello`, no client states.**
- `src/transport/crypto.sig` — `TlsEngine` wraps SChannel via `win32` (`cred_handle`/`ctx_handle`
  as `[2]u64`), holds `keys: [4]KeySet`, `initial_send_buf`/`initial_send_len`, `send_buf`/
  `send_len`, `is_server`. `init(is_server)`, `feedCryptoData(level, data) HandshakeResult`,
  `startHandshake(server_name) HandshakeResult`, `deriveKeys`, `encrypt`/`decrypt`,
  `unprotectHeader`. `startHandshake` has **zero callers**. `crypto.sig` imports only
  `win32`, `packet`, `crypto` (platform) — it does **not** currently import `tls13`.
- `src/transport/conn.sig` — imports `transport_crypto` (= `crypto.sig`), `win32`, `packet`,
  `crypto_stream`, etc. `tick()` has a **server-only** idle→handshaking branch
  (`self.state == .idle and self.is_server`, ~L663) that derives Initial keys via
  `transport_crypto.deriveInitialKeys(dcid, is_server, version)` and processes the first Initial;
  the client falls through `else if (self.state == .idle) return .idle;` (~L782) forever.
  `dispatchFrames` CRYPTO arm feeds `self.tls.feedCryptoData` and installs TLS keys **only** inside
  `if (@hasDecl(w32, "getTls13Engine"))` (~L1062, ~L1122) — dead on Windows because only
  `linux_platform.sig` declares `getTls13Engine`. The `.datagram` arm (~L1215) does
  `_ = self.datagrams.onReceive(buf[dg.data_offset..dg_end]);` — **result discarded**.
  `assembleSendPacket` serializes Initial-level CRYPTO from `tls.initial_send_buf` (~L2004) and
  DATAGRAM/STREAM frames only when `state == .connected`. Handshake packets are coalesced into a
  1500-byte buffer in `tick()` (~L900). `feedAndRespond` (~L1439) mirrors `tick`'s server idle
  branch and the key-sync `@hasDecl` branches (~L1631/1645) for the server-side Initial test path.
- `src/transport/linux_platform.sig` — the `win32` alias on non-Windows. Hosts a `TlsContext`
  pool with an embedded `tls13.Tls13Engine` per slot; `AcquireCredentialsHandleW` initializes the
  **server** engine only (`if (is_server) ...initServer()`); `AcceptSecurityContext` drives the
  server engine for real; `InitializeSecurityContextW` is a **stub** (emits 0 bytes, sets ALPN
  "zpm", flips `handshake_complete = true`). `getTls13Engine(phCredential)` returns the pooled
  engine. `win32.sig` (Windows) has **no** `getTls13Engine`, no tls13.
- `src/transport/datagram.sig` — `DatagramHandler` has `out_queue` (16 slots) only; `queueSend`/
  `dequeueSend`/`peekSend`/`onReceive`. **No inbound queue.** `onReceive` is `*const` and merely
  returns the slice if `enabled` and within `max_size`.
- `src/transport/mesh_transport.sig` — `Mesh` struct wraps `*conn.Connection`. `broadcastGossip`
  (queueSend, no `.connected` precondition yet), `pollGossip` (reads **outbound** `dequeueSend`!),
  `sendCheckpointBatch`/`readCheckpointBatch`, `onChallenge` (Ed25519). The inline tests use the
  **synthetic path**: `initClient` both sides, force `tls.state`, manual in-process queue/ring
  transfer (`dequeueSend` → `queueSend`; `send_buf.read` → `onStreamData`). These stand-ins must be
  removed.
- `build.sig` — transport modules registered via `addModule`+`wire`; tests via
  `addTest(ctx, test_all, "<name>", "<root>.sig", &.{importEntry(...)})`. `tls13` is already a
  registered module (`ctx.addModule("tls13", "src/transport/tls13.sig")`). `win32_path` seam:
  `src/platform/win32.sig` on Windows else `src/transport/linux_platform.sig`. `test-conn`,
  `test-mesh-transport`, `test-integration`, `test-http-transport`, `mesh-node` compile-step all
  present. `test-game`/`test-solana` are separate aggregates.

## Decision 1 — Where the TLS 1.3 client lives, and how keys reach `conn` on both platforms

The requirements lock the client to pure-Sig `tls13.sig` (FR1) and require QUIC key-sync to work on
**both** platforms without the win32-only `getTls13Engine` asymmetry (FR4). Two integration shapes
are viable:

- **Option A — keep the engine inside the `win32`/`linux_platform` pool, add `getTls13Engine` to
  `win32.sig` too.** Rejected: it perpetuates the SChannel-shaped indirection, requires editing
  `win32.sig` (which the requirements say to leave alone for the mesh), and leaves the engine
  reachable only through a credential-handle pool keyed by `cred_handle[0]`, which is fragile and
  platform-coupled.

- **Option B (CHOSEN) — give `crypto.sig`'s `TlsEngine` its own embedded `tls13.Tls13Engine` field
  and drive the whole mesh handshake through it, independent of SChannel/the platform pool.**
  `crypto.sig` is already a first-class transport module and can `@import("tls13")` exactly as it
  imports `win32`/`packet`/`crypto`. The engine becomes reachable from `conn.sig` as
  `self.tls.tls13` on every platform, so the `@hasDecl(w32, "getTls13Engine")` branches are replaced
  by a direct, platform-independent key-sync. This is the minimal, additive change that satisfies
  FR4.1–FR4.3 and keeps the mesh off SChannel entirely.

Concretely, `crypto.sig`'s `TlsEngine` gains:

```
tls13_engine: tls13.Tls13Engine = .{},   // embedded pure-Sig engine (mesh path)
use_tls13: bool = false,                   // true when driven via the tls13 mesh path
```

`conn.sig` installs keys by reading `self.tls.tls13_engine.*_keys` directly (no `getTls13Engine`,
no credential-handle pool). The SChannel fields (`cred_handle`/`ctx_handle`) and the existing
SChannel `feedCryptoData`/`startHandshake` are left intact for the HTTP/3 client elsewhere; the mesh
simply does not use them. This confines the win32-only path to non-mesh code and makes the mesh
deterministic and single-sourced.

Rationale for embedding in `crypto.sig` rather than in `conn.sig` directly: `conn.sig` already holds
`self.tls: transport_crypto.TlsEngine` and routes all crypto (keys, encrypt/decrypt,
`feedCryptoData`) through it. Embedding the tls13 engine in that same struct keeps the one TLS
abstraction `conn` depends on, avoids adding a new field/import surface to `conn`, and means the
Initial/Handshake/1-RTT key slots and the tls13 engine live side by side in one place.

## Decision 2 — Client TLS 1.3 state machine in `tls13.sig` (FR1)

`tls13.sig` is extended additively (the server code is untouched; NFR4). Add client-side handshake
states to `HandshakeState`:

```
pub const HandshakeState = enum(u8) {
    idle,
    wait_client_hello,       // server
    wait_client_finished,    // server
    wait_server_hello,       // client (NEW)
    wait_server_finished,    // client (NEW) — EE+Cert+CV+Finished flight
    connected,
    failed,
};
```

Add to `Tls13Engine`:

- `pub fn initClient() Tls13Engine` — mirrors `initServer()` but sets `is_server = false`,
  `state = .wait_server_hello`, generates the client X25519 keypair into `eph_private`/`eph_public`
  (`getrandom` seed → `X25519.recoverPublicKey`), and defaults ALPN to `"zpm"` (so client and server
  advertise the same protocol; FR1.2). The client must have `transport_params` set by the caller
  (`setTransportParams`) before `buildClientHello`, exactly as the server does.
- `pub fn buildClientHello(self: *Tls13Engine) HandshakeError` — writes a conformant ClientHello
  into `self.output_buf`, sets `self.output_len`, and `self.transcript.update(...)` with the exact
  bytes written. Contents (FR1.2): `legacy_version = TLS_12 (0x0303)`; 32-byte `random` (getrandom);
  `legacy_session_id` (32 random bytes — stored for ServerHello echo validation);
  `cipher_suites = [TLS_AES_128_GCM_SHA256]`; `legacy_compression_methods = [0]`; extensions
  `supported_versions = [TLS_13]`, `supported_groups = [x25519]`, `signature_algorithms =
  [ecdsa_secp256r1_sha256]` (so the server's existing ECDSA-P256 CertificateVerify is advertised as
  acceptable), `key_share = {x25519, eph_public}`, `alpn = "zpm"`, and
  `quic_transport_params (0x39) = self.transport_params[0..transport_params_len]`. Reuse the existing
  `writeU16`/`writeU24` helpers and the `ExtType`/`NamedGroup`/`SigScheme` constants.
- `pub fn handleServerHello(self, data) HandshakeError` — parse the ServerHello: validate handshake
  type (`server_hello`), skip `legacy_version`+`random`, read and (loosely) validate the
  `legacy_session_id_echo` matches what the client sent, confirm `cipher_suite ==
  TLS_AES_128_GCM_SHA256`, then walk extensions to find `supported_versions == TLS_13` and
  `key_share` with group `x25519`, copying the server's 32-byte public key into
  `self.client_key_share` (reused field name; here it holds the *peer* share). Compute
  `self.shared_secret = X25519.scalarmult(self.eph_private, server_share)`. Update the transcript
  with the ServerHello bytes, then call the existing `deriveHandshakeSecrets()` (it reads the shared
  secret and transcript identically for client and server; the per-direction secrets
  `client_hs_secret`/`server_hs_secret` are already both derived). Transition to
  `.wait_server_finished`.
- Server encrypted flight parsing (FR1.4). Because QUIC delivers the server's EncryptedExtensions +
  Certificate + CertificateVerify + Finished as Handshake-level CRYPTO (a single contiguous flight
  after reassembly), parse them in sequence inside `processMessage`'s `.wait_server_finished` arm:
  - **EncryptedExtensions** — walk extensions; extract the `quic_transport_params (0x39)` value into
    an output field so `conn` can decode the peer params (see `handleServerFlight` output below).
    Update transcript.
  - **Certificate** — parse the single CertificateEntry, capturing the DER into a scratch field
    (reuse `cert_der`/`cert_der_len` to hold the *peer* cert for the loopback test). Update
    transcript.
  - **CertificateVerify** — read the signature scheme (`ecdsa_secp256r1_sha256`) and DER signature,
    reconstruct the signed content (`0x20 × 64 || "TLS 1.3, server CertificateVerify" || 0x00 ||
    transcript_hash`) exactly as the server builds it, and verify with
    `crypto.sign.ecdsa.EcdsaP256Sha256` against the public key extracted from the peer certificate.
    See **Decision 3** for the loopback-trust validation rule. Update transcript.
  - **server Finished** — recompute `finished_key = HKDF-Expand-Label(server_hs_secret, "finished",
    "", 32)` and `verify_data = HMAC(finished_key, transcript_hash_before_finished)`, compare in
    constant time (`constTimeEql`) against the received `verify_data`. Mismatch → `.verify_failed`.
    Update transcript with the server Finished.
  - After the server Finished verifies, call `deriveApplicationSecrets()` (identical schedule), then
    `buildClientFinished` into `output_buf` using `client_hs_secret` as the base secret (the client's
    Finished uses the client handshake traffic secret), update the transcript with the client
    Finished, set `state = .connected`, and report `complete = true`.
- `pub fn buildClientFinished(self) HandshakeError` — mirror `writeFinished` but with
  `client_hs_secret`: `finished_key = HKDF-Expand-Label(client_hs_secret, "finished", "", 32)`,
  `verify_data = HMAC(finished_key, self.transcript.peek())`, framed as a `finished` handshake
  message in `output_buf`.
- `processMessage` dispatch is extended with `.wait_server_hello` (feed = ServerHello; emit nothing;
  set `handshake_keys_available = true`) and `.wait_server_finished` (feed = the server
  EE/Cert/CV/Finished flight; emit the client Finished; set `complete = true`,
  `application_keys_available = true`, and populate the ProcessResult transport-params fields).

ProcessResult additions for the client path (so `conn` can read peer params and ALPN): reuse the
existing `ProcessResult` fields — `output_len` (client Finished), `complete`,
`handshake_keys_available`, `application_keys_available`, `alpn`/`alpn_len`. Add
`peer_transport_params: [512]u8` + `peer_transport_params_len: u16` to `ProcessResult` to carry the
server's QUIC transport params up (the server path can populate these too for symmetry, but `conn`
already has the server's own params locally).

### Key-direction symmetry note

`deriveHandshakeSecrets`/`deriveApplicationSecrets` already derive **both** `client_*` and `server_*`
secrets and both `*_handshake_keys`/`*_app_keys`. The only role-dependent choice is *which* key set a
peer uses to encrypt vs decrypt at each level. That selection is made in `conn.sig` (Decision 4), not
in `tls13.sig`, so no new per-direction logic is needed inside the engine beyond what already exists.

## Decision 3 — CertificateVerify validation rule (loopback trust)

Assumption A3 is resolved here. The existing server engine (`writeCertificate`/
`writeCertificateVerify`) signs the transcript with its own ECDSA-P256 key and emits its own
certificate DER; there is no CA chain. For M1–M3 (loopback, in-process, one trust domain) the client
**verifies the server's CertificateVerify signature against the public key carried in the server's
own Certificate message** (self-consistent signature check), and does **not** perform PKI/CA path
validation. This proves the handshake transcript is authentic and the server holds the private key
for the presented certificate — sufficient for the loopback milestones and consistent with the Out of
Scope item "server-certificate PKI validation beyond loopback trust". The failure mode is explicit:
a signature that does not verify returns `.signature_failed`/`.verify_failed`, the engine transitions
to `.failed`, and the handshake stalls (reported honestly per AC9), never forced green.

If the server certificate DER cannot be parsed to recover a P256 public key, that is a fatal
`.decode_error` for the client. For the loopback test the server must have a certificate+key loaded
(the server already requires `private_key_loaded`); the test wires a fixed test certificate/key into
the server engine. See Testability for how the test obtains that key material.

## Decision 4 — Client-initiation path and cross-platform key-sync in `conn.sig` (FR3, FR4)

### Client initiation (FR3)

Add a client idle branch in `tick()` as the inverse of the server branch, before the fall-through
`else if (self.state == .idle) return .idle;`:

```
if (self.state == .idle and !self.is_server) {
    // first tick only
    ensure self.tls.tls13_engine is a client engine (initClient) and use_tls13 = true
    encode local transport params → self.setTlsTransportParams(...)   // into tls13 engine
    buildClientHello → copy into self.tls.initial_send_buf, set initial_send_len
    derive client Initial keys: deriveInitialKeys(our_dcid, is_server=false)  → install at .initial
    retain self.client_initial_ks for later (so our own Initial can be re-sent/decrypted symmetric to server)
    self.state = .handshaking; telem.conn_state = handshaking
    // fall through to the handshaking send phase, which assembles+sends the Initial CRYPTO
}
```

The DCID the client uses for its Initial keys is the destination CID it will put in the Initial
packet header (the server derives the *same* Initial secret from that DCID, RFC 9001 §5.2). The
existing client `initClient` already generates CIDs; the Initial keys are derived from the DCID the
client places in the long header. The server's existing idle branch derives Initial keys from the
DCID it receives, so as long as the client's Initial header DCID equals the value the client used for
`deriveInitialKeys`, both sides agree. The implementer must confirm the header DCID written by
`assembleSendPacket` for the client's Initial matches `our_dcid`; if `assembleSendPacket` already
writes the connection's chosen DCID, pass that same CID to `deriveInitialKeys`.

**Initial padding (FR3.2, NFR6).** RFC 9000 §14.1 requires a client Initial-bearing UDP datagram to
be ≥1200 bytes. The handshaking send path coalesces into a 1500-byte buffer. Add PADDING: after
`assembleSendPacket` builds the client's Initial-containing datagram, if the total client-Initial
datagram length `< 1200`, append PADDING frames (zero bytes are valid PADDING, RFC 9000 §19.1) up to
1200 before encryption-length accounting — i.e. reserve the padding inside the Initial packet payload
so the encrypted packet is ≥1200. The cleanest placement is in `assembleSendPacket` when
`space == .initial and !self.is_server`: after serializing the CRYPTO frame, memset the remainder of
the packet payload up to the 1200 boundary with 0x00 PADDING and extend the payload length
accordingly (this is applied only to the client's Initial; server Initials are not required to pad).
Edge case: ensure the padding is inside the AEAD-protected payload and counted in `payload_len` so
header length fields and decryption agree.

### Cross-platform key-sync (FR4)

Replace the two `if (@hasDecl(w32, "getTls13Engine"))` blocks in `dispatchFrames` (and the two in
`feedAndRespond`) with direct access to `self.tls.tls13_engine`. After
`self.tls.feedCryptoData(level, crypto_data)` has fed a reassembled CRYPTO message to the tls13 engine
(see below), install keys from the embedded engine based on **role**:

```
const eng = &self.tls.tls13_engine;
// handshake keys
if (eng.client_handshake_keys.valid and eng.server_handshake_keys.valid) {
    const hs = @intFromEnum(EncryptionLevel.handshake);
    // encrypt with our own direction, decrypt with peer's — conn swaps per need like Initial.
    self.tls.keys[hs] = toKeySet(if (self.is_server) eng.server_handshake_keys else eng.client_handshake_keys);
    self.handshake_peer_keys ... // retain peer handshake keys for the recv key-swap, mirroring client_initial_ks
}
// one_rtt keys, same pattern with *_app_keys
```

This requires the mesh handshake to actually run through the tls13 engine rather than SChannel. The
cleanest way is to route `conn`'s CRYPTO handling through tls13 when `self.tls.use_tls13` is set:
`crypto.sig` gains a `feedCryptoDataTls13(level, data)` (or `feedCryptoData` branches on `use_tls13`)
that calls `self.tls13_engine.processMessage(data)` and maps the engine's `ProcessResult` into the
existing `HandshakeResult` shape (output bytes split into Initial vs Handshake level using the
engine's `server_hello_len` on the server and the client-Finished-only output on the client; peer
transport params copied into `HandshakeResult.transport_params`). `conn.dispatchFrames` already
consumes `HandshakeResult`, so once `feedCryptoData` returns tls13-sourced output and the key-sync
reads `self.tls.tls13_engine`, the server idle branch and the new client idle branch both drive the
same engine and the whole machine runs identically on Windows and Linux.

**Encrypt/decrypt key direction.** QUIC uses the sender's traffic secret to protect and the peer's to
remove protection. The existing code already demonstrates the pattern for Initial keys
(`client_initial_ks` retained; `tls.keys[initial]` swapped between client/server keys around recv).
Apply the same for handshake and 1-RTT: retain the *peer* handshake/app key sets in new
`Connection` fields (e.g. `peer_handshake_ks`, `peer_app_ks`) and swap them into
`self.tls.keys[level]` around the decrypt call in the receive phase, mirroring the existing
`need_key_swap`/`client_initial_ks` logic (~L827). The send path uses `self.tls.keys[level]` holding
the connection's own-direction keys.

### Transport-param exchange and completion

When `feedCryptoData` reports `complete`, the existing `dispatchFrames` completion block already
transitions `.handshaking → .connected`, sets `pending_handshake_done` on the server, and decodes
`hs_result.transport_params` into `self.peer_params` (updating stream/datagram limits). The client
path reuses this exact block: the client fills `HandshakeResult.transport_params` from the server's
EncryptedExtensions (parsed in Decision 2), so the client's `peer_params` get populated identically.
The server likewise learns the client's params from the ClientHello's `0x39` extension (the existing
server `handleClientHello` already stores client params for EE echo; extend it only if needed to
surface them to `conn` — but the server already encodes its own params and the client's params are
not strictly required for M1–M3 beyond datagram/stream limits, which default to 1200/64). AC2
(matching 1-RTT keys + exchanged transport params) is satisfied by: both engines deriving identical
`*_app_keys` from the shared secret and transcript, and both `conn`s decoding the peer's `0x39`
params.

## Decision 5 — Inbound datagram delivery buffer (FR5)

Extend `datagram.sig`:

- Add an inbound ring to `DatagramHandler`: `in_queue: [queue_capacity]QueueSlot`, `in_head: u8`,
  `in_tail: u8`, initialized in `init()` alongside the outbound ring.
- Add `pub fn enqueueReceived(self: *DatagramHandler, data: []const u8) bool` — validates
  `enabled`/`max_size` (same gate as `onReceive`), copies the payload into the next inbound slot
  (so it survives the next socket `recv`; FR5.4), returns false if the ring is full or oversized.
- Add `pub fn dequeueReceived(self: *DatagramHandler) ?[]const u8` — returns the next inbound
  payload slice (into the owned slot buffer) or null when empty (FR5.3).

In `conn.dispatchFrames` `.datagram` arm (FR5.2), replace
`_ = self.datagrams.onReceive(buf[dg.data_offset..dg_end]);` with:

```
if (self.datagrams.onReceive(buf[dg.data_offset..dg_end])) |payload| {
    _ = self.datagrams.enqueueReceived(payload);   // COPY out of recv_buf into the inbound ring
}
```

The copy inside `enqueueReceived` is what makes the payload outlive `recv_buf` (which the next
`recv` overwrites). `onReceive` stays `*const` and unchanged (it still gates enabled/size); the new
`enqueueReceived` performs the owning copy. This is additive — all existing `datagram.sig` tests
continue to pass.

## Decision 6 — Mesh transport on the real wire (FR6)

Edit `mesh_transport.sig`:

- `broadcastGossip` — add the precondition first: `if (self.conn.state != .connected) return
  error.NotConnected;` then the existing size check and `queueSend` (FR6.1, AC7).
- `pollGossip` — rewrite to read the **inbound** queue:
  `return self.conn.datagrams.dequeueReceived();` (FR6.2, AC7). It no longer touches `dequeueSend`
  or re-validates through `onReceive` (validation now happens on ingress in `dispatchFrames`).
- `sendCheckpointBatch`/`readCheckpointBatch` — unchanged (FR6.3); the stream path already flushes
  when `connected`.
- **Rewrite the inline tests** (FR6.4, FR6.5, AC5) to drive two **real** `Connection`s to
  `.connected` via honest alternating `tick()` over loopback UDP, then exercise gossip and the
  checkpoint batch across the socket. Remove all synthetic-key assignment, forced `tls.state`, and
  manual `dequeueSend→queueSend` / `send_buf.read→onStreamData` transfers.

### Loopback test harness (shared by M1/M2/M3)

Model on the existing `integration_test.sig` loopback pattern but **without** synthetic keys:

1. Module-level statics: `var client_storage: streams.StreamArray`, `var server_storage:
   streams.StreamArray`, `var client_conn: conn.Connection`, `var server_conn: conn.Connection`
   (these are multi-MB; must be module-level `var`, never stack locals).
2. Bind the server to a concrete loopback port (bind `127.0.0.1:0`, read back the OS-assigned port
   via `getLocalAddr`), then `initClient` the client pointed at that server address. Both on
   `0x0100007F`. The server is `initServer`; the client is `initClient` — this is the real
   client/server split, not two clients.
3. Load the fixed test certificate + ECDSA-P256 key into the **server** engine
   (`server_conn.tls.tls13_engine.loadCertificate(cert_der, key_raw)` via a helper on `conn`, or by
   setting it before the first server tick). The client needs no certificate (no client auth).
4. Drive a bounded loop (e.g. up to 200 iterations): `client.tick()` then `server.tick()`,
   breaking when both report `.connected`. Assert **both** reach `ConnState.connected` (M1, AC1) and
   that `client_conn.tls.keys[one_rtt].valid` and `server_conn.tls.keys[one_rtt].valid`, with the
   client's and server's derived 1-RTT key material matching (AC2). Observed progression must be
   `idle → handshaking → connected` on both peers.
5. **M2:** after `.connected`, build a 184-byte payload, `client_mesh.broadcastGossip(&payload)`,
   then continue ticking until `server_mesh.pollGossip()` returns the payload. Assert the bytes equal
   the sent payload and that `server_conn.telem` recordReceived / the inbound queue reflect a real
   socket crossing (not an in-process copy). AC3.
6. **M3:** `client_mesh.sendCheckpointBatch(&batch_10016)`, tick until the server's stream manager
   has reassembled the full batch, `server_mesh.readCheckpointBatch(sid, &out)`, assert
   byte-identical and length 10,016. AC4.

If the handshake cannot be driven to `.connected`, the test fails loudly and the deliverable reports
the stall point (which flight, which `HandshakeState`, which key level), per AC9/NFR1 — never forced
green.

## Decision 7 — Build/test wiring (FR7)

`tls13` is already a registered module. Two wiring changes in `build.sig`:

1. **`crypto.sig` now imports `tls13`.** Add `try wire(ctx, transport_crypto, "tls13",
   "src/transport/tls13.sig");` next to the existing `transport_crypto` wires. Add
   `importEntry("tls13", "src/transport/tls13.sig")` to every `addTest`/`addModule` consumer whose
   closure includes `transport_crypto` **and compiles `crypto.sig` as part of its graph** — namely
   `test-transport-crypto`, `test-conn`, `test-mesh-transport`, `test-scheduler`, `test-integration`,
   `test-server-initial`, and the `mesh-node` compile step. (The implementer verifies the exact set
   by compiling; any step that pulls `transport_crypto` must now also resolve `tls13`.)
2. **M1 loopback test.** Add `test-quic-loopback` via `addTest` with the full `conn` closure seam
   (mirror `test-conn`): `importEntry("win32", win32_path)`, `packet`, `transport_crypto`,
   `recovery`, `streams`, `datagram`, `telemetry`, `udp`, `crypto_stream`, `tls13`, `conn`.
   Decision: **put the M1 handshake test and the M2/M3 on-the-wire tests all in
   `mesh_transport.sig`'s inline `test{}` blocks** (they already drive `Mesh` over `conn`), and run
   via the existing `test-mesh-transport` step; add a dedicated `test-quic-loopback` step pointing at
   a small new root (or at `conn.sig` with an added loopback `test{}`) **only if** a handshake test
   independent of `mesh_transport` is wanted. Recommended: keep M1/M2/M3 in `test-mesh-transport`
   (one real-wire harness) and additionally add `test-quic-loopback` as the explicitly-named M1 gate
   pointing at the same harness root, so the acceptance command `sig build test-quic-loopback` exists
   as AC1 names it. Both steps need the identical importEntry seam set above.

Run everything with `sig build test --summary all` (NFR8: if the known sig 0.6.3 cache issue appears,
use `--cache-dir .sig-cache/native-fresh --global-cache-dir .sig-cache/native-global`; never delete
existing caches/outputs). `test-game`/`test-solana` are separate aggregates and must stay green
(NFR5) — they are unaffected because the changes are confined to transport modules.

## Error handling (per operation that can fail)

- **ClientHello build buffer overflow** (`buildClientHello`): fatal, returns `.buffer_overflow`,
  engine → `.failed`; `conn` leaves `state == .idle` and the connection never advances (reported, not
  masked). Not logged beyond the existing `writeStdout` debug lines.
- **ServerHello parse / missing key_share / unsupported version / cipher mismatch**
  (`handleServerHello`): fatal, `.decode_error`/`.missing_key_share`/`.unsupported_version`/
  `.no_shared_cipher`; engine → `.failed`; handshake stalls at `wait_server_hello`. Caller
  (`conn`) sees `HandshakeResult.err != .none` and transitions `.handshaking → .closed` via the
  existing error block.
- **X25519 scalarmult failure**: fatal, `.internal_error`; same handling as above.
- **CertificateVerify signature invalid / cert DER unparseable** (Decision 3): fatal,
  `.signature_failed`/`.decode_error`; engine → `.failed`; handshake stalls at
  `wait_server_finished`. This is the security-critical check — never bypassed to force completion.
- **server Finished verify_data mismatch**: fatal, `.verify_failed`; same as above.
- **Initial-key DCID mismatch** (client/server derive different Initial secrets): manifests as the
  server failing to decrypt the client Initial (existing `DECRYPT FAIL` debug path) and the
  handshake never starting on the server; recoverable only by fixing the DCID agreement — reported as
  a stall at server `idle`.
- **Datagram inbound ring full** (`enqueueReceived`): non-fatal, returns false; the datagram is
  dropped (RFC 9221 datagrams are unreliable by contract). No state change, no log. Gossip is
  latest-wins, so a full ring under burst is acceptable; `pollGossip` drains it.
- **`broadcastGossip` before connected**: recoverable, returns `error.NotConnected` to the caller
  (AC7); no datagram queued.
- **`broadcastGossip` oversized / queue full**: recoverable, `error.TooLarge` /
  `error.StreamUnavailable` (existing behavior, unchanged).
- **`sendCheckpointBatch` no stream available / short write**: recoverable,
  `error.StreamUnavailable` / `error.ShortWrite` (existing behavior, unchanged).
- **Socket send/recv errors** inside `tick()`: existing behavior (silently retried next tick; QUIC
  tolerates loss). The loopback test tolerates `would_block` by continuing the tick loop.
- **Handshake does not reach `connected` within the loop bound** (test): the test fails with an
  explicit error and the deliverable reports the last observed `ConnState` and `HandshakeState` on
  both peers (AC9).

## Input validation (external inputs)

- **ClientHello/ServerHello/EE/Cert/CV/Finished bytes** (from the peer, via CRYPTO frames): every
  length field is bounds-checked against the message/body length before use (reuse the server's
  existing defensive style — `if (pos + N > body.len) return .decode_error;`). Required: handshake
  type byte, 3-byte length, X25519 share length == 32, cipher == `TLS_AES_128_GCM_SHA256`, version ==
  `TLS_13`. Any violation → `.decode_error` (fatal to the handshake). The reassembled CRYPTO flight
  is capped by `crypto_stream.buf_size` and the engine's `output_buf`/scratch sizes.
- **QUIC transport params (`0x39`)**: optional in the sense that absence does not crash — if the peer
  omits it, `conn` keeps its defaults (datagram 1200, 64 streams); if present, it is decoded by the
  existing `decodeTransportParams`, which already validates lengths and returns an error that `conn`
  ignores safely (keeps defaults).
- **Gossip payload** (`broadcastGossip` input): required `len <= 1200` (datagram cap), else
  `error.TooLarge`. Non-negative by type.
- **Checkpoint batch** (`sendCheckpointBatch` input): bounded by the 64 KB stream ring; a batch
  larger than free ring space yields a short write → `error.ShortWrite`. The ~10,016-byte max MGCK
  batch fits in one write.
- **Inbound datagram payload** (`enqueueReceived`): validated by `onReceive`'s enabled/`max_size`
  gate before the copy; oversized/disabled → dropped.

## Invariant ownership

- **"Only the client sends the first Initial; only the server reacts to it."** Owned by `conn.tick()`
  (the two mutually exclusive idle branches, gated on `self.is_server`). Rationale: `tick()` is the
  single driver of connection state; putting the role split anywhere else would desync state from the
  socket pump.
- **"QUIC keys at each level are installed from the one tls13 engine, same on every platform."** Owned
  by `crypto.sig`'s `TlsEngine` (embedded `tls13_engine`) and read by `conn` directly. Rationale: a
  single engine instance per connection removes the platform-conditional `getTls13Engine` indirection
  and guarantees Windows/Linux parity (FR4).
- **"Transcript hash integrity across the flight."** Owned by `tls13.Tls13Engine` (every message
  parsed/produced updates `self.transcript`; `peek()` is used for Finished/secret derivation so the
  hasher state is never destroyed, matching the existing server code). Rationale: both Finished MACs
  and all traffic secrets depend on an exact, ordered transcript; centralizing it in the engine is the
  only correct place.
- **"Inbound datagram payloads outlive `recv_buf`."** Owned by `datagram.DatagramHandler`
  (`enqueueReceived` copies into an owned slot). Rationale: the handler owns datagram storage; `conn`
  must not hand out slices into `recv_buf`.
- **"Mesh I/O only moves when `connected`."** Owned by `mesh_transport.Mesh` (the `broadcastGossip`
  precondition) backed by `conn`'s send gate (`assembleSendPacket` only frames DATAGRAM/STREAM when
  `state == .connected`). Rationale: QUIC forbids 1-RTT data before keys exist.

## Testability

- **Unit-testable in isolation:** `datagram.enqueueReceived`/`dequeueReceived` (ring round-trip,
  full-ring drop, oversized reject — add alongside the existing `datagram.sig` tests);
  `tls13.initClient`/`buildClientHello` byte-shape (parse the produced ClientHello back and assert the
  extensions); `mesh_transport.onChallenge` (already covered). A pure in-process
  `tls13` client↔server test (feed each other's `output_buf` directly, no sockets) that asserts both
  engines derive identical `client_app_keys`/`server_app_keys` — this isolates the TLS state machine
  from QUIC and is the fastest signal that Decision 2/3 are correct. Recommended as an added
  `test{}` block in `tls13.sig` wired via a new `test-tls13` addTest (certificate/key material fixed
  in-test).
- **Integration-testable (loopback, real sockets):** M1/M2/M3 as in Decision 6 — two real
  `Connection`s, honest `tick()`, real UDP on `127.0.0.1`, real derived keys. These are the milestone
  gates.
- **A design-for-testability note:** embedding the tls13 engine in `TlsEngine` (Decision 1) is what
  makes the handshake unit-testable without SChannel and without a platform pool — the test can
  construct engines and feed bytes directly. The alternative (engine hidden in the credential pool)
  would force every test through the win32 seam. This confirms Decision 1 is the testable choice.

## Files to modify (exact)

- `src/transport/tls13.sig` — add client states, `initClient`, `buildClientHello`,
  `handleServerHello`, server-flight parsing (EE/Cert/CV/Finished), `buildClientFinished`,
  `ProcessResult` peer-transport-param fields; extend `processMessage` dispatch. (Additive; server
  code untouched.)
- `src/transport/crypto.sig` — add `tls13_engine` + `use_tls13` fields to `TlsEngine`,
  `@import("tls13")`, a `feedCryptoData` branch (or `feedCryptoDataTls13`) that drives the embedded
  engine and maps its `ProcessResult` into `HandshakeResult`, and a client-init entry
  (`startHandshakeTls13`/engine `initClient`) used by `conn`. (Minimal, additive — NFR3; SChannel
  path preserved.)
- `src/transport/conn.sig` — client idle→handshaking branch in `tick()` (and mirror in
  `feedAndRespond` if the Initial test path needs it); Initial padding to ≥1200; replace the four
  `@hasDecl(w32, "getTls13Engine")` branches with direct `self.tls.tls13_engine` key-sync; add
  `peer_handshake_ks`/`peer_app_ks` retention + recv key-swap; populate client peer params.
- `src/transport/datagram.sig` — inbound ring (`in_queue`/`in_head`/`in_tail`), `enqueueReceived`,
  `dequeueReceived`; init them in `init()`. Add inbound-ring `test{}` blocks.
- `src/transport/mesh_transport.sig` — `broadcastGossip` `.connected` precondition; `pollGossip` →
  `dequeueReceived`; rewrite inline tests to the real-wire harness (remove synthetic path).
- `build.sig` — wire `tls13` into `transport_crypto` and every closure that compiles `crypto.sig`;
  add `test-quic-loopback` addTest (and ensure `test-mesh-transport` carries `tls13`); optional
  `test-tls13` for the pure in-process engine test.
- `src/transport/crypto_stream.sig` — only if the client's reassembly of the server flight needs an
  additive tweak; expected **no change** (the server path already reassembles multi-message flights).

## Out of scope (restated)

M4 cross-device PC↔phone; any public-network path (`loopback_only` stays default, public gate
disabled); SChannel-based mesh handshake; full PKI/CA validation; rewrites of the tls13 server,
`crypto.sig` AEAD/header-protection/`deriveInitialKeys`, `crypto_stream`, `packet`, `recovery`,
`streams`, outbound datagram, or youtube/tls-http-client/botguard; stale-doc fixes
(`run_tests.ps1`/`CONTRIBUTING.md`) beyond what landing the tests strictly needs; multi-peer mesh,
auth hardening, idle-timeout/retransmit-under-loss hardening (M5).

## Assumptions carried forward (from requirements, confirmed against source)

- **A1** (line drift): confirmed — symbols located by pattern during design; implementers do the same.
- **A2** (fixed `TLS_AES_128_GCM_SHA256` + X25519): confirmed — the server engine hardcodes both;
  the client advertises exactly that pair.
- **A3** (CertificateVerify validation): resolved to loopback-trust self-signature verification
  (Decision 3).
- **A4** (`sig build test` is the entry point): confirmed from `build.sig`; manual `sig test -M…`
  avoided.
- **A5** (run dir under the workspace): the design file is written under
  `c:\Just-Things\Projects\sb0\zpm\.agents\pipeline\2026-10-15_02-14-11\`, inside the ZPM workspace,
  so the design-loop `fileCheck` resolves.
