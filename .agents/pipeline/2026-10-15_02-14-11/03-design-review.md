# Design Review — Real QUIC/TLS 1.3 Mesh Handshake + On-the-Wire Data Path (M1–M3)

Reviewed: `02-design.md` against `01-requirements.md`, with every claim about existing code
verified against live source in `c:\Just-Things\Projects\sb0\zpm` (branch
`feat/distributed-mmorpg-infra`).

**Verdict: CHANGES_REQUESTED** (3 HIGH, 5 MEDIUM, 4 NIT).

The core architecture (Option B — embed `tls13.Tls13Engine` in `crypto.sig`'s `TlsEngine` and drive
both roles through it) is sound and the design's reading of the existing primitives is largely
accurate. The blocking issues are: a direct design-vs-requirements conflict on `linux_platform.sig`
(FR2 / AC10), an unspecified ALPN mismatch that will make the loopback handshake fail, and an
underspecified server-side initialization of the embedded engine. The remaining MEDIUMs are
ambiguities that will cause an implementer to guess.

---

## Findings

### 1. HIGH — Design contradicts FR2 and AC10 by not modifying `linux_platform.sig`

Requirements FR2.1/FR2.2 explicitly require replacing the stub `InitializeSecurityContextW` and
allocating the client engine in `AcquireCredentialsHandleW` **in `src/transport/linux_platform.sig`**.
AC10's expected commit file list names `src/transport/linux_platform.sig`. But the design's chosen
Decision 1 (Option B) routes the entire mesh handshake through `crypto.sig`'s embedded engine and
**bypasses the platform pool entirely**. The design's "Files to modify (exact)" section does **not**
list `linux_platform.sig` at all.

Verified: `linux_platform.sig` has the stub at `InitializeSecurityContextW` (L891, sets
`handshake_complete = true` at L925) and `AcquireCredentialsHandleW` initializes only the server
engine (L770–771); `getTls13Engine` at L1098. The design's description of these is accurate — but it
then declares them dead for the mesh and leaves them untouched.

This is a genuine conflict, not a NIT: following the design produces a commit that does **not** match
AC10's file list and does **not** satisfy FR2 as literally written.

CONCRETE FIX: Resolve the conflict explicitly in the design, one of two ways, and state which:
(a) **Preferred, consistent with Option B:** Add a sentence to Decision 1 and to the requirements
reconciliation stating that FR2 is **superseded** by Option B — the mesh no longer uses the
`win32`/`linux_platform` SChannel-shim pool, so `linux_platform.sig` is intentionally *not* modified,
and AC10's expected file list drops `linux_platform.sig`. Flag this as a requirements deviation for
the user to confirm. (b) Alternatively, keep FR2 and additionally wire the client engine in
`linux_platform.sig` for parity — but the design already argues (correctly) that this perpetuates the
rejected Option A indirection, so (a) is the coherent choice. Either way the ambiguity between
"bypass it" (design body) and "modify it" (FR2 + AC10 + Files-to-modify omission) must be removed.

### 2. HIGH — Server default ALPN is `"h3"`, not `"zpm"`; the loopback handshake will mismatch ALPN unless the harness sets it

The design (Decision 2, `initClient`) says the client "defaults ALPN to `"zpm"` (so client and server
advertise the same protocol; FR1.2)" and asserts client and server advertise the same protocol.
Verified against source: `initServer()` (tls13.sig L200) hardcodes the server ALPN to `"h3"`:

```
e.alpn_list[0] = 'h'; e.alpn_list[1] = '3'; e.alpn_list_len = 2;
```

There is a `setAlpn()` helper (tls13.sig, confirmed) but neither the design's server-engine
initialization nor the Decision 6 test harness (steps 1–6) calls `server...setAlpn("zpm")`. If the
client sends ALPN `"zpm"` and the server echoes `"h3"` in EncryptedExtensions, ALPN does not match.
FR1.2 requires "ALPN `"zpm"` (must match the server's ALPN)".

CONCRETE FIX: In Decision 6 step 3 (and in the `crypto.sig` server-init path, see Finding 4), require
an explicit `server_conn.tls.tls13_engine.setAlpn("zpm")` before the first server tick, OR change the
embedded server engine's default ALPN to `"zpm"` for the mesh. State the chosen protocol string once
and apply it to both peers. Also specify whether the client *validates* the EE ALPN echo or merely
records it (the design's `handleServerHello`/EE-parse text does not say); for M1 a non-fatal record is
acceptable but it must be stated.

### 3. HIGH — Embedded server `tls13_engine` initialization is unspecified; default `.{}` is not a usable server engine

Decision 1 adds `tls13_engine: tls13.Tls13Engine = .{}` to `crypto.sig`'s `TlsEngine`. The design
spells out a client-init entry (`startHandshakeTls13`/`initClient`) but never says how the **server's**
embedded engine is initialized. Verified: `Tls13Engine{}` default gives `state = .idle` and
`is_server = true` **but does not generate the X25519 keypair** — only `initServer()` does
(`getrandom` seed → `X25519.recoverPublicKey`, tls13.sig L200). An engine left at `.{}` has
`eph_public = 0`, so the ServerHello key_share is all-zero and the X25519 shared secret is wrong on
both sides; the handshake derives mismatched keys and M1 fails.

Separately, `TlsEngine.init(is_server)` (crypto.sig L115) currently calls SChannel
`AcquireCredentialsHandleW`; it does nothing to the new embedded engine. So the embedded engine for
BOTH roles needs explicit setup and `use_tls13 = true`.

CONCRETE FIX: Specify in the `crypto.sig` section exactly where the embedded engine is initialized —
e.g. `TlsEngine.init(is_server)` additionally does
`engine.tls13_engine = if (is_server) tls13.Tls13Engine.initServer() else tls13.Tls13Engine.initClient();`
and sets `use_tls13 = true` for the mesh path (or a dedicated `initMeshTls13(is_server)` entry the
mesh harness calls). State that the server engine then needs `setTransportParams`, `setAlpn("zpm")`,
and `loadCertificate(...)` before its first `processMessage`, and the client needs
`setTransportParams` + `setAlpn("zpm")` before `buildClientHello`.

### 4. MEDIUM — `our_dcid` for client Initial-key derivation is never pinned to the exact source field

Decision 4 says "derive client Initial keys: `deriveInitialKeys(our_dcid, is_server=false)`" and notes
the implementer "must confirm the header DCID written by `assembleSendPacket` for the client's
Initial matches `our_dcid`". Verified: `assembleSendPacket` writes the long-header `dst_cid` from
`self.remote_cids[self.active_remote_cid]` (conn.sig ~L1950), and `initClient` seeds
`remote_cids[0]` via `generateRandomCid` (conn.sig ~L521). The server derives Initial keys from the
received header DCID (conn.sig L709–713). So agreement holds **iff** the client derives from exactly
`self.remote_cids[self.active_remote_cid]`. Leaving `our_dcid` as an undefined placeholder invites the
implementer to pass the client's own SCID or a fresh CID, which silently breaks Initial decryption
(the design even lists this as the "Initial-key DCID mismatch" failure mode).

CONCRETE FIX: State verbatim: "the client derives Initial keys with
`deriveInitialKeys(self.remote_cids[self.active_remote_cid].slice(), false, self.version)`, the same
CID `assembleSendPacket` writes as the Initial long-header DCID." Remove the "implementer must
confirm" hedge and make it a rule.

### 5. MEDIUM — Server-path routing through the new `use_tls13` branch is asserted but not wired for the server

Decision 4 claims "the server idle branch and the new client idle branch both drive the same engine
and the whole machine runs identically on Windows and Linux." Verified: the server idle branch
(conn.sig L663) and `dispatchFrames` CRYPTO arm (L1059) call `self.tls.feedCryptoData(level, data)`,
which today dispatches to `w32.AcceptSecurityContext` / `w32.InitializeSecurityContextW`
(crypto.sig L228/L252) — i.e. **real SChannel on Windows**, not tls13. The design's `feedCryptoData`
`use_tls13` branch is described only in general terms. For the "identical on both platforms" claim to
hold, the server's `feedCryptoData` must take the tls13 branch too, which requires `use_tls13 = true`
on the server engine (tied to Finding 3) and a defined mapping of the server's tls13 `ProcessResult`
(ServerHello split via `server_hello_len`) into `HandshakeResult`.

CONCRETE FIX: In the `crypto.sig` section, state that `feedCryptoData` branches on `use_tls13` at the
top for **both** roles: when set, it calls `self.tls13_engine.processMessage(data)` and maps
`ProcessResult` → `HandshakeResult` (ServerHello bytes `[0..server_hello_len]` → Initial level, rest →
Handshake level, as the existing split block at conn.sig L1119–L1160 already expects; client output is
Finished-only at Handshake level; copy `peer_transport_params` → `HandshakeResult.transport_params`).
Note the SChannel branch is taken only when `use_tls13 == false` (HTTP/3 path).

### 6. MEDIUM — `ProcessResult.alpn` is `[64]u8` but `HandshakeResult.alpn` is `[32]u8`

The design says to map the tls13 `ProcessResult` into the existing `HandshakeResult`. Verified:
`tls13.ProcessResult.alpn` is `[64]u8` (tls13.sig) and `crypto.HandshakeResult.alpn` is `[32]u8`
(crypto.sig L63). A naive `@memcpy` across these differently-sized arrays is a compile error / needs a
bounded copy. The design does not mention the size difference.

CONCRETE FIX: Specify a bounded copy: `const n = @min(pr.alpn_len, 32); @memcpy(hs.alpn[0..n],
pr.alpn[0..n]); hs.alpn_len = n;` For `"zpm"`/`"h3"` (≤3 bytes) this is harmless, but state it so the
implementer doesn't write a fixed-size array assignment.

### 7. MEDIUM — Loopback bind addressing is misstated; `initServer` binds `0.0.0.0`, not `127.0.0.1`

Decision 6 step 2 says "Bind the server to a concrete loopback port (bind `127.0.0.1:0` …). Both on
`0x0100007F`." Verified: `initServer` binds `sin_addr = 0x00000000` (0.0.0.0), not `127.0.0.1`
(conn.sig ~L553); `initClient` binds its *own* socket to `0x0100007F` and sets `peer_addr =
server_addr` passed by the caller (conn.sig ~L513). So the client must be pointed at
`127.0.0.1:<server_port>` even though the server bound `0.0.0.0`. `getLocalAddr` returns the bound
`sockaddr_in` (udp.sig L114) whose `sin_addr` will be `0.0.0.0` — the harness must substitute
`0x0100007F` for the destination address and only take the port from `getLocalAddr`.

CONCRETE FIX: Correct step 2 to: "`initServer(&server_storage, 0)` binds `0.0.0.0:<ephemeral>`; read
the assigned port via `server_conn.socket.getLocalAddr()`; construct the client's `server_addr` as
`{ .sin_addr = 0x0100007F, .sin_port = htons(that_port) }` and pass it to
`initClient(&client_storage, server_addr, 0)`." Do not rely on `getLocalAddr().addr.sin_addr` for the
destination.

### 8. MEDIUM — No recv-side key-swap exists today for handshake/1-RTT; design must own that it is new, not "mirror existing"

Decision 4 says to retain `peer_handshake_ks`/`peer_app_ks` and "swap them into `self.tls.keys[level]`
around the decrypt call … mirroring the existing `need_key_swap`/`client_initial_ks` logic (~L827)."
Verified: the existing `need_key_swap` only triggers for `level == .initial`
(`need_key_swap = (level == .initial and self.client_initial_ks.valid)`, conn.sig L827 and L1555).
There is **no** handshake/1-RTT recv swap today, and the current server key-sync installs only the
server's own-direction keys into `self.tls.keys[level]` (conn.sig L1066–L1130), so inbound
Handshake/1-RTT packets are currently decrypted with the wrong (own) keys. This is net-new logic in
both `tick()` and the receive path, not a mirror.

CONCRETE FIX: State that the recv key-swap at `.handshake` and `.one_rtt` is **new**: generalize the
`need_key_swap` condition to all three levels, add `peer_handshake_ks`/`peer_app_ks` fields populated
from `eng.{client|server}_handshake_keys`/`_app_keys` (peer direction = the opposite of
`self.is_server`), and swap them in around the decrypt in both the `tick()` recv phase (~L820–L881)
and `feedAndRespond` (~L1555–L1594). Enumerate all four current `.initial`-only swap sites that need
generalizing.

### 9. NIT — "handshake path is integer-only" overstated; X25519/ECDSA/HKDF are the std primitives

Overview and NFR2 claim the handshake path is "integer-only." The reused primitives
(`X25519.scalarmult`, `EcdsaP256Sha256.verify`, HKDF/HMAC) are the standard library's and are not
literally integer-only arithmetic in the project's sense. This matches the *existing* server engine,
so it is consistent, but the "integer-only in the handshake path" phrasing is imprecise.

CONCRETE FIX: Reword to "allocator-free and caller-owned-buffer, consistent with the existing server
engine" and drop "integer-only" for the TLS handshake (reserve that claim for the on-chain code the
AGENTS guide refers to).

### 10. NIT — `cert_der`/`cert_der_len` reused to hold the *peer* cert collides with server fields

Decision 2 says the client parses the server Certificate "capturing the DER into a scratch field
(reuse `cert_der`/`cert_der_len` to hold the *peer* cert …)." Verified: `cert_der`/`cert_der_len` are
the engine's *own* certificate (set by `loadCertificate`, tls13.sig L220) and are used by the server's
`writeCertificate`. For a client engine these are unused, so reuse is safe — but overloading the field
name for "own cert" vs "peer cert" is a readability trap.

CONCRETE FIX: Prefer a dedicated `peer_cert_der`/`peer_cert_der_len` (or at least a code comment that
on a client the field holds the peer cert). Low cost, additive, avoids confusion with the server path.

### 11. NIT — ClientHello extension omission: `signature_algorithms` placement/`server_name` not addressed

FR1.2 and Decision 2 list the ClientHello extensions. Verified the server parses only
`supported_versions`/`key_share` from the ClientHello (tls13.sig L347–L380) and does not require
`signature_algorithms` or SNI. The design advertises `signature_algorithms = [ecdsa_secp256r1_sha256]`
(good, matches the server's CV scheme) but does not state whether SNI (`server_name`, ExtType 0) is
sent. For loopback it is unnecessary.

CONCRETE FIX: State explicitly "no `server_name`/SNI extension (not required for loopback; the server
ignores it)" so the implementer does not add unverified parsing on the server side (which would be
scope creep against NFR4).

### 12. NIT — `test-quic-loopback` vs `test-mesh-transport` placement left as a recommendation, not a decision

Decision 7 recommends keeping M1/M2/M3 in `test-mesh-transport` and "additionally add
`test-quic-loopback` as the explicitly-named M1 gate pointing at the same harness root." AC1 names
`sig build test-quic-loopback` as an acceptance command. Leaving this as "recommended … only if …"
risks the named gate not existing, failing AC1/AC8 mechanically.

CONCRETE FIX: Make it a hard decision: `test-quic-loopback` MUST be registered via `addTest` (AC1
names it), pointing at the real-wire harness root, with the full `conn` closure seam. Whether M2/M3
also live under `test-mesh-transport` is secondary, but the named step must exist.

---

## Verified Assumptions (confirmed against source)

- **Server-only TLS engine, no client leg.** `tls13.sig` has `initServer()` (L200), `processMessage`
  dispatching only `wait_client_hello`/`wait_client_finished` (L245), `handleClientHello` (L286),
  `buildServerFlight` (L410), `writeServerHello`/`writeEncryptedExtensions`/`writeCertificate`/
  `writeCertificateVerify`/`writeFinished` (L452/525/570/604/652), `handleClientFinished` (L683),
  `deriveHandshakeSecrets`/`deriveApplicationSecrets` (L710/735). No `initClient`/`handleServerHello`
  — confirmed. `HandshakeState` enum has only `idle, wait_client_hello, wait_client_finished,
  connected, failed` — confirmed.
- **File-local helpers exist.** `hkdfExpandLabel` (L760), `deriveQuicKeysFromSecret` (L790), `readU24`
  (L807), `writeU24` (L816), `constTimeEql` (L822), `readU16` (L803), `writeU16` (L811) — all present,
  so Decision 2's "reuse `writeU16`/`writeU24`/`ExtType`/`NamedGroup`/`SigScheme`" is valid.
- **Transcript uses `peek()` not destructive `finalResult()`** in `handleClientFinished`,
  `deriveHandshakeSecrets`, `deriveApplicationSecrets` — confirmed (L693/726/746), so the client's
  Finished/secret derivation can mirror the server exactly.
- **Server CertificateVerify** signs `0x20×64 || "TLS 1.3, server CertificateVerify" || 0x00 ||
  transcript_hash` with `EcdsaP256Sha256`, DER-encoded (tls13.sig L604–L650) — matches Decision 3's
  reconstruction. Server Certificate emits a single DER entry (L570–L600) from which the client can
  recover the P256 public key.
- **Server EncryptedExtensions emits the `0x39` quic_transport_params extension** (tls13.sig L525–L560)
  and ALPN — so FR1.4's "extract peer QUIC transport params from EE" is feasible.
- **`ProcessResult` already carries `server_hello_len`, `alpn`/`alpn_len`,
  `handshake_keys_available`, `application_keys_available`, `complete`, `err`** — confirmed; only
  `peer_transport_params`/`peer_transport_params_len` are new (as the design states).
- **`crypto.sig`.** `TlsEngine` has `cred_handle`/`ctx_handle` as `[2]u64`, `keys: [4]KeySet`,
  `initial_send_buf`/`initial_send_len`, `send_buf`/`send_len`, `is_server` (L74–L104). Imports
  `win32`/`packet`/`crypto` only, **not** `tls13` (L7–L9). `startHandshake` exists (L347) with no
  functional callers (only comments reference it). `KeySet` is `{key:[16], iv:[12], hp_key:[16],
  valid}` — field-identical to `tls13.QuicKeys`, so `toKeySet` is a trivial copy. `HandshakeResult`
  has `transport_params:[512]u8` (so peer params fit) but `alpn:[32]u8` (see Finding 6).
- **`feedCryptoData` dispatches to SChannel** (`AcceptSecurityContext`/`InitializeSecurityContextW`,
  crypto.sig L228/L252) — confirming the `use_tls13` branch is required to divert the mesh off
  SChannel (relevant to Findings 3 and 5).
- **`conn.sig`.** Server-only idle branch `self.state == .idle and self.is_server` (L663); client
  fall-through `else if (self.state == .idle) return .idle;` (L781–L782); four
  `@hasDecl(w32, "getTls13Engine")` key-sync sites (L1062, L1122, L1631, L1645); `.datagram` arm
  discards `onReceive` (`_ = self.datagrams.onReceive(...)`, L1215); existing `need_key_swap` is
  `.initial`-only (L827, L1555); completion block decodes `transport_params` into `peer_params`
  (L1174–L1188); `assembleSendPacket` serializes Initial CRYPTO from `tls.initial_send_buf`
  (~L2004) and gates DATAGRAM/STREAM on `state == .connected`; no PADDING logic exists today.
  `feedAndRespond` mirrors the server idle + key-sync branches (L1439–L1650). `initClient`/`initServer`
  exist (L507/L546); datagrams are enabled by default in `initCommon` (`enabled=true`, `max_size=1200`,
  L616–L618), so M2 ingress gating passes.
- **`datagram.sig`.** `out_queue` only, `queue_capacity = 16`, `QueueSlot`, `init()`,
  `queueSend`/`dequeueSend`/`peekSend`/`onReceive` (`*const`, gates `enabled`/`max_size`). No inbound
  ring. `max_datagram_size = 1200`. — confirmed; FR5 additions are genuinely new and additive.
- **`mesh_transport.sig`.** `broadcastGossip` has no `.connected` precondition (L59–L62); `pollGossip`
  reads outbound `dequeueSend` then re-validates via `onReceive` (L68–L71); inline tests use the
  synthetic path (`initClient` both sides, forced `tls.state = .idle`, manual
  `dequeueSend→queueSend`, `send_buf.read→onStreamData`) (L142–L228). — confirmed; FR6.4/FR6.5/AC5
  removals are real.
- **`build.sig`.** `tls13` already registered (`ctx.addModule("tls13", ...)`, L1224);
  `transport_crypto` wired with `win32`/`packet`/`crypto` but **not** `tls13` (L1220–L1223);
  `win32_path` seam (L344–L348); `test-conn` (L1305), `test-mesh-transport` (L1325),
  `test-integration`/`test-server-initial` (L1391/L1402), `test-transport-crypto` (L1296),
  `test-scheduler` (L1312), `mesh-node` compile step (~L1339) all present; no `test-quic-loopback`
  exists yet. — confirmed.
- **`udp.sig`** exposes `bind`, `recv`, `send`, `getLocalAddr`, `init` (L49–L114) — the harness
  primitives exist (but see Finding 7 on bind address).
- **`linux_platform.sig`** stub `InitializeSecurityContextW` (L891, forces `handshake_complete=true` at
  L925), `AcquireCredentialsHandleW` server-only engine init (L770–L771), `AcceptSecurityContext`
  (L782), `getTls13Engine` (L1098) — all confirmed as described (but see Finding 1 on whether to touch
  it).

## Unverified / Wrong Assumptions

- **WRONG (Finding 2):** "client and server advertise the same protocol" / client defaults ALPN to
  `"zpm"` "so client and server advertise the same protocol." The server defaults to `"h3"`
  (tls13.sig L200); nothing in the design sets the server to `"zpm"`. ALPN will mismatch unless the
  harness/init calls `setAlpn("zpm")` on the server.
- **WRONG (Finding 7):** "Bind the server to … `127.0.0.1:0` … Both on `0x0100007F`." `initServer`
  binds `0.0.0.0` (conn.sig ~L553), not `127.0.0.1`.
- **OVERSTATED (Finding 8):** "mirroring the existing `need_key_swap`/`client_initial_ks` logic" for
  handshake/1-RTT recv. The existing swap is `.initial`-only; handshake/1-RTT recv key-swap does not
  exist and is net-new.
- **UNDERSPECIFIED (Finding 3 & 5):** "the server idle branch … already drives the same engine" and
  "the whole machine runs identically on Windows and Linux." Today the server path drives **SChannel**
  via `feedCryptoData`, and the embedded `tls13_engine = .{}` default is not a usable server engine
  (no keypair). Both require the new `use_tls13` branch and explicit `initServer()`/`setAlpn`/
  `loadCertificate` on the embedded engine, which the design does not spell out.
- **UNVERIFIED (acknowledged by the design, A1):** exact line numbers. The design states implementers
  locate by symbol; all symbol-level claims above were verified, and line numbers in this review are
  the current values at review time and may drift.
- **NOT A SIZE PROBLEM, but noted:** `ProcessResult.alpn [64]` vs `HandshakeResult.alpn [32]`
  (Finding 6) — the design's "map ProcessResult into HandshakeResult" silently assumes compatible
  shapes; it needs a bounded copy.
