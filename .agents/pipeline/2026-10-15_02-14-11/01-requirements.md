# Requirements — Real QUIC/TLS 1.3 Mesh Handshake + On-the-Wire Data Path (M1–M3)

## Summary

The ZPM QUIC stack (`c:\Just-Things\Projects\sb0\zpm`, branch `feat/distributed-mmorpg-infra`)
contains a real pure-Sig TLS 1.3 **server** and a complete set of tested QUIC crypto primitives,
but the handshake **never starts**: there is no TLS 1.3 **client** leg, no client-initiation path
in `conn.tick()`, no inbound datagram delivery buffer, and `mesh_transport` gossip/checkpoint are a
local-queue stand-in that never crosses the socket. This feature implements the missing client half
and wires it end-to-end so two real `Connection`s complete a genuine handshake over loopback UDP and
move datagram and stream payloads across the socket.

The work is delivered through three objectively-gated milestones, all host-tested on loopback
(`127.0.0.1`) in-process:

- **M1** — handshake completes on loopback (both peers reach `connected` with matching 1-RTT keys and
  exchanged transport params).
- **M2** — a 184-byte gossip datagram crosses the UDP socket and is delivered to the peer.
- **M3** — a ~10,016-byte checkpoint batch crosses the socket on a reliable stream and reassembles
  identically on the peer.

M4 (cross-device PC↔phone over LAN) and any public-network path are explicitly **out of scope** for
this run. The architecture is locked to the pure-Sig `tls13.sig` engine for **both** client and
server on the mesh; SChannel is not used for the mesh.

### Grounding and assumptions

Requirements below are grounded in the authoritative investigations
(`09-quic-handshake-investigation.md`, `05-transport-investigation.md`,
`07-android-mesh-playbook.md`) and were spot-verified against live source on branch
`feat/distributed-mmorpg-infra`:

- `src/transport/tls13.sig` has `initServer()` (L200) and `HandshakeState` enum (L84), but **no**
  `initClient()` / `handleServerHello` — confirmed.
- `src/transport/conn.sig` contains the server-only idle→handshaking guard
  (`self.state == .idle and self.is_server and hdr.is_long and hdr.pkt_type == .initial`, L1463) and
  the `@hasDecl(w32, "getTls13Engine")` key-sync branches (L1062, L1122, L1631, L1645) that are dead
  on Windows (`getTls13Engine` is declared only in `linux_platform.sig`) — confirmed.
- The transport sources named in the task (`tls13.sig`, `conn.sig`, `linux_platform.sig`,
  `datagram.sig`, `mesh_transport.sig`, `crypto.sig`, `crypto_stream.sig`, `packet.sig`,
  `recovery.sig`, `streams.sig`, `udp.sig`, `build.sig`) all exist — confirmed via directory listing.

Assumptions (flagged for the design review to confirm):

- **A1.** The exact line numbers cited in the task (e.g. `linux_platform.sig:891`, `conn.sig:671`,
  `conn.sig:1062`) are from the earlier investigation snapshot and may have drifted; the design/
  implementation will locate the current call sites by symbol/pattern, not by hardcoded line.
- **A2.** The TLS 1.3 ciphersuite is fixed to `TLS_AES_128_GCM_SHA256` and the key-exchange group to
  X25519, matching the existing server engine; no cipher/group negotiation beyond that single pair is
  required for M1–M3.
- **A3.** The server certificate / CertificateVerify path uses whatever signature scheme the existing
  server engine already emits; the client's CertificateVerify handling must verify what the server
  actually sends. If the existing server self-signs or uses a fixed test key, the client verification
  requirement is "accept the server's own emitted certificate chain for the loopback test" rather than
  full PKI validation (loopback trust). The design must state which.
- **A4.** `sig build test --summary all` is the live test entry point; manual `sig test -M…` and
  `run_tests.ps1` are broken on sig 0.6.3 and will not be used.
- **A5.** The pipeline run/artifact directory stays under
  `c:\Just-Things\Projects\sb0\zpm\.agents\pipeline\2026-10-15_02-14-11` (inside the workspace root)
  so the design-loop `fileCheck` stop-condition resolves.

## Functional Requirements

### FR1 — TLS 1.3 client state machine (`src/transport/tls13.sig`)

- FR1.1 Add `initClient()` that generates an X25519 keypair and sets the engine to the client role,
  mirroring `initServer()` but in reverse.
- FR1.2 Add `buildClientHello(out)` producing a standards-conformant ClientHello: random,
  legacy_session_id, cipher `TLS_AES_128_GCM_SHA256`, `supported_versions = TLS1.3`,
  `supported_groups = x25519`, a `key_share` entry, ALPN `"zpm"` (must match the server's ALPN), and
  the QUIC transport-parameters extension `0x39`.
- FR1.3 Add `handleServerHello` that parses the server `key_share`, runs `X25519.scalarmult` to the
  shared secret, and calls the existing `deriveHandshakeSecrets`.
- FR1.4 Parse the server's EncryptedExtensions (extracting the peer QUIC transport params),
  Certificate, CertificateVerify (verifying the server signature), and server Finished (HMAC
  `verify_data` check).
- FR1.5 Derive application secrets via the existing `deriveApplicationSecrets`, then produce
  `buildClientFinished(out)`.
- FR1.6 Add client-side states to the handshake-state enum (e.g. `wait_server_hello`,
  `wait_server_finished`) alongside the existing server states.
- FR1.7 Reuse the existing server helpers and crypto primitives (X25519, HKDF schedule, AEAD,
  Finished/HMAC); do not rewrite them. Keep the client code integer-only and allocation-discipline
  consistent with the existing server code.

### FR2 — Platform client engine wiring (`src/transport/linux_platform.sig`)

- FR2.1 Replace the stub `InitializeSecurityContextW` (currently emits zero bytes and fakes
  completion) with real calls into the new `tls13` client engine: first call (no input) → build
  ClientHello into the output token and return `SEC_I_CONTINUE_NEEDED`; subsequent calls → feed input
  via the client `processMessage`, emit the next flight, and return `SEC_E_OK` + ALPN **only** on real
  handshake completion.
- FR2.2 Allocate the client engine in `AcquireCredentialsHandleW` for OUTBOUND credentials (today only
  the server engine is initialized there).
- FR2.3 Leave `win32.sig` / SChannel unchanged; the mesh uses `tls13` on both platforms.

### FR3 — Client-initiation path in `conn.tick()` (`src/transport/conn.sig`)

- FR3.1 When `self.state == .idle and !self.is_server`, on the first tick: ensure the client
  credential/engine exists, call it to produce the ClientHello, place the ClientHello as Initial-level
  CRYPTO (`tls.initial_send_buf`), derive the client's own Initial keys via
  `deriveInitialKeys(dcid, is_server=false)`, transition to `.handshaking`, and let the existing send
  phase assemble and send the Initial. This mirrors the existing server idle branch, inverted.
- FR3.2 Pad the client Initial packet to ≥ 1200 bytes per RFC 9000 §14.1.
- FR3.3 Preserve the existing server idle→handshaking branch and the rest of the `tick()` pump
  (recv, dispatch, send) unchanged except for the additions above.

### FR4 — Cross-platform QUIC key-sync (`src/transport/conn.sig`)

- FR4.1 Route QUIC handshake/1-RTT key installation through the `tls13` engine on **both** platforms
  so `tls.keys[handshake]` and `tls.keys[one_rtt]` become valid regardless of OS, eliminating the
  `@hasDecl(w32, "getTls13Engine")` Windows-only asymmetry (the decl exists only in
  `linux_platform.sig`).
- FR4.2 Make the `tls13` engine reachable from the transport-crypto layer directly rather than via the
  win32-only `getTls13Engine` declaration.
- FR4.3 After a completed handshake, both peers' `tls.keys[handshake]` and `tls.keys[one_rtt]` must be
  valid on Windows (the current build target) as well as Linux/Android.

### FR5 — Inbound datagram delivery buffer (`src/transport/datagram.sig` + `conn.sig`)

- FR5.1 Add a small receive ring (`in_queue`) to `DatagramHandler`.
- FR5.2 In `conn.dispatchFrames`, change the `.datagram` arm to **copy** the received payload out of
  `recv_buf` into the inbound ring instead of discarding `onReceive(...)`'s result.
- FR5.3 Add `DatagramHandler.dequeueReceived() ?[]const u8` returning the next inbound payload (or
  null when empty).
- FR5.4 The copied payload must survive the next socket `recv` (i.e. not alias the overwritten
  `recv_buf`).

### FR6 — Mesh transport on the real wire (`src/transport/mesh_transport.sig`)

- FR6.1 `broadcastGossip` keeps `queueSend` but adds the precondition
  `if (self.conn.state != .connected) return error.NotConnected`.
- FR6.2 Rewrite `pollGossip` to read the **inbound** queue (`dequeueReceived`), not the outbound
  `dequeueSend`.
- FR6.3 Keep `sendCheckpointBatch` / `readCheckpointBatch` on the reliable-stream path (which already
  flushes when connected).
- FR6.4 Rewrite the inline `mesh_transport` tests to drive **two real `Connection`s** to `.connected`
  via honest alternating `tick()` over loopback UDP (`127.0.0.1`) and assert that gossip (184-byte
  datagram) and a ~10,016-byte checkpoint batch genuinely cross the socket — asserted via telemetry
  `recordSent`/`recordReceived` counters or inbound-queue contents, **not** an in-process queue copy.
- FR6.5 Remove all synthetic-key, forced-state, and manual in-process queue-transfer stand-ins from the
  mesh/handshake tests.

### FR7 — Build and test wiring (`build.sig`)

- FR7.1 Add a loopback handshake test entry (e.g. `test-quic-loopback`) via `addTest`, or extend an
  existing transport test, crossing the win32 socket seam exactly like the existing
  `conn`/`test-http-transport` entries (`win32` → `src/platform/win32.sig` on Windows else
  `src/transport/linux_platform.sig`), wiring the full `conn` dependency closure
  (`win32`, `packet`, `transport_crypto`, `recovery`, `streams`, `datagram`, `telemetry`, `udp`,
  `crypto_stream`, `tls13`) via `addModule`/`wire`/`importEntry`.
- FR7.2 All new modules/tests are run with `sig build <step> --summary all`.

## Non-Functional Requirements

- NFR1 **No synthetic shortcuts.** A milestone pass obtained via synthetic keys, forced
  `ConnState`, or in-process queue copies does **not** count. The handshake must complete over real
  sockets with real derived keys.
- NFR2 **Allocation / integer discipline.** New on-chain-adjacent transport code follows the existing
  convention: caller-owned buffers, no allocator in the handshake path, integer-only where the server
  engine already is.
- NFR3 **Minimal, additive changes to shared modules.** Only touch `crypto.sig` / `crypto_stream.sig`
  if strictly necessary, and keep such edits minimal and additive. Do not modify unrelated modules
  (youtube / tls-http-client / botguard / SChannel beyond what the mesh handshake strictly needs).
- NFR4 **Reuse, don't rewrite.** The existing tls13 server, `crypto.sig` AEAD/header-protection/
  `deriveInitialKeys`, `crypto_stream`, `packet`, `recovery`, `streams`, and datagram outbound are
  reused as-is.
- NFR5 **No regressions.** Existing transport tests (`test-conn`, `test-integration`,
  `test-mesh-transport`, `test-http-transport`) and the `test-game` / `test-solana` suites must stay
  green.
- NFR6 **RFC conformance for interop.** Client Initial padded to ≥1200 bytes (RFC 9000 §14.1);
  ClientHello extensions and the QUIC transport-params extension `0x39` conform to TLS 1.3 / QUIC.
- NFR7 **Determinism / testability.** The chosen pure-Sig path must be loopback-testable in one
  process without a network or external certificate authority.
- NFR8 **Toolchain resilience.** If the known sig 0.6.3 cache issue appears, use
  `--cache-dir .sig-cache/native-fresh --global-cache-dir .sig-cache/native-global`; never delete
  existing caches or outputs.
- NFR9 **Git hygiene.** On success, commit on `feat/distributed-mmorpg-infra` staging only the files
  actually changed, by exact name; never `git add -A`; do not stage `.agents/pipeline` artifacts,
  `sig-out`, or unrelated files; no branch create/switch, no git-config change, no force-push, no PR.

## Acceptance Criteria

1. **M1 — handshake on loopback.** A test (`test-quic-loopback` via `addTest`, or an extended existing
   transport test) drives two real `Connection`s with honest alternating `tick()` and asserts BOTH
   reach `ConnState.connected`. The observed state progression is `idle → handshaking → connected` on
   both peers (replacing the prior probe's permanent `idle/idle`).
2. **M1 — key + param agreement.** After the handshake, both peers hold matching 1-RTT keys and have
   exchanged QUIC transport parameters; `tls.keys[handshake]` and `tls.keys[one_rtt]` are valid on
   Windows.
3. **M2 — datagram on the wire.** A 184-byte gossip payload sent via client `broadcastGossip` is
   received by the server via `pollGossip` after crossing the UDP socket, asserted via telemetry
   `recordSent`/`recordReceived` counters or the inbound receive queue — not an in-process copy.
4. **M3 — stream on the wire.** A ~10,016-byte checkpoint batch sent via `sendCheckpointBatch` is
   reassembled byte-identically on the peer via `readCheckpointBatch`, with the bytes having traversed
   the socket.
5. **No synthetic state remains.** The mesh/handshake tests contain no synthetic key installation,
   no forced `ConnState`, and no manual in-process queue transfer; grep/review of those tests confirms
   their removal.
6. **No regressions.** `sig build test --summary all` from `c:\Just-Things\Projects\sb0\zpm` passes
   the new M1/M2/M3 tests AND the existing `test-conn`, `test-integration`, `test-mesh-transport`,
   `test-http-transport` tests with no regression; `sig build test-game` and `sig build test-solana`
   remain green.
7. **Mesh precondition enforced.** `broadcastGossip` returns `error.NotConnected` when the connection
   is not in `.connected`, and `pollGossip` reads the inbound (`dequeueReceived`) path.
8. **Build wiring correct.** The new test step compiles with the full `conn` dependency closure wired
   through the win32 seam; `sig build` reports the step as present and passing.
9. **Honest failure reporting.** If the handshake cannot be made to complete over real sockets, the
   deliverable reports exactly where it stalls (which flight, which state, which key level) with
   compiler/runtime evidence, rather than forcing state or installing synthetic keys to turn a test
   green.
10. **Scoped commit.** The final commit on `feat/distributed-mmorpg-infra` stages only the changed
    files by exact name (expected: `src/transport/tls13.sig`, `src/transport/linux_platform.sig`,
    `src/transport/conn.sig`, `src/transport/datagram.sig`, `src/transport/mesh_transport.sig`,
    `build.sig`, plus any strictly-necessary minimal `crypto.sig`/`crypto_stream.sig` edit) and
    excludes `.agents/pipeline`, `sig-out`, and unrelated files.

## Out of Scope

- M4 (cross-device PC ↔ Galaxy S26 Ultra over Wi-Fi LAN) and the `mesh-node` cross-compile/deploy —
  a separate hands-on step.
- Any public-network path; `loopback_only` stays the default and the public-network gate stays
  disabled.
- SChannel-based mesh handshake, server-certificate PKI validation beyond loopback trust, and the
  Windows SChannel key-export (SECPKG_ATTR) route — superseded by standardizing on `tls13.sig`.
- Rewrites of the existing tls13 server, `crypto.sig` AEAD/header-protection/`deriveInitialKeys`,
  `crypto_stream`, `packet`, `recovery`, `streams`, datagram outbound, or any
  youtube/tls-http-client/botguard code.
- Fixing stale project docs (`run_tests.ps1`, `CONTRIBUTING.md`) beyond what is strictly required to
  land the tests.
- Multi-peer mesh, challenge/response auth hardening, idle-timeout/retransmit-under-loss hardening
  (investigation milestone M5) — not required for M1–M3.
