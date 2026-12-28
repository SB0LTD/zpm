# Requirements: ZPM Layer 0 Foundation Modules (distributed-mmorpg-infrastructure)

## Summary

Implement the four pure, Layer 0 ZPM modules the MineGrind distributed-MMORPG design
designates as `[DESIGNED]` building blocks, plus property-based tests that prove the
design's Correctness Properties. All work happens in the ZPM checkout
(`c:\Just-Things\Projects\sb0\zpm`) on the already-checked-out branch
`feat/distributed-mmorpg-infra`. The authoritative sources are the approved
`design.md` and `requirements.md` in the sibling MineGrind spec folder
(`c:\Just-Things\Projects\sb0\minegrind\.kiro\specs\distributed-mmorpg-infrastructure\`).

The four modules are:

1. **`game_token`** — SPL-style integer token accounting (Balance `MGTB`, Mint `MGTM`),
   with caller-owned decode, encode, and pure `transfer`/`mintTo` transitions.
2. **`mesh_wire`** — canonical gossip message (`MGGP`) and checkpoint batch (`MGCK`)
   byte codecs. Signature bytes carried but not verified here.
3. **`checkpoint_core`** — pure batch-validation state machine (`Verdict`, `classify`,
   `RetryState`) that mirrors `ledger_world.applyRefs` with no divergence.
4. **`receipt_verifier`** — binds an external callback to exactly one authorized action
   before any effect.

Each module must be wired into `build.sig` alongside the existing game/solana modules,
and each new property-based test must be wired into the existing `test-game` and/or
`test-solana` steps so the validation gate exercises them. The run finishes by running
both gate commands and committing the staged work on the current branch. No PR, no
network transport, no external wallets, no real ad provider, no DEX/redemption, no
real-money value, and no claim of validator-tested status for any artifact.

This run delivers DESIGNED / COMPILED-and-unit-tested Layer 0 code only.

## Conventions this work must match (observed in the ZPM checkout)

- Modules live under `src/game/` (not `src/solana/`): `state_wire.sig`,
  `action_wire.sig`, `ledger_world.sig`, `action_funding.sig` are all there. The new
  modules follow the same placement, so `game_token.sig`, `mesh_wire.sig`,
  `checkpoint_core.sig`, `receipt_verifier.sig` go under `src/game/`.
- Record header convention (from `state_wire.sig`): 4-byte ASCII magic at offset 0,
  version byte `= 1` at offset 4 (`InvalidHeader` otherwise), reserved byte `= 0` at
  offset 5 (`NonCanonical` otherwise), additional reserved/padding bytes checked and
  rejected as `NonCanonical` when nonzero.
- Little-endian via `src/solana/le.sig` (`putLe`/`getLe`/`readU64`); the existing
  `state_wire`/`action_wire` modules carry private `put`/`get` helpers of the identical
  shape, so the new codecs may follow either but must stay byte-exact and LE.
- Caller-owned decode convention: `decodeXInto(input, out: *Record) Error!void`
  (matches `decodePlayerInto`/`decodeNodeInto`/`decodeMonsterInto`), avoiding aggregate
  returns on constrained ABIs. Encode returns a fixed-size `[N]u8` array.
- Closed error sets per module (`error{...}`), exhaustive, matching the design.
- `ledger_world` exposes `Key = [32]u8`, `Rules`, `Player`, `Node`, `Monster`,
  `Action`, `Context`, `ResourceViews`, `applyRefs`, and `sameKey`. `checkpoint_core`
  must reference these exact types.
- `action_funding.Gate` is the consent state machine `receipt_verifier` should reuse
  the discipline of (no self-authorizing callback reaches a verified state).
- Tests follow `tests/test_ledger_game.sig` / `tests/test_solana_core.sig` style: a
  `main(init: std.process.Init)` entry, a `check(bool)`/`rejects(expected, result)`
  helper pair, an `assertions` counter, and a final `PASS: {d} assertions` line. The
  pure assertion harness is `src/core/sig_testing.sig` (`sig_testing`).
- Build wiring uses `ctx.addModule(name, path)` and `addContract(ctx, step, name,
  path, &.{deps})`; the `test-game` and `test-solana` steps already exist.

## Functional Requirements

### FR1 — `game_token` module (`src/game/game_token.sig`)

FR1.1 Define `pub const Error = error{ InvalidLength, InvalidHeader, NonCanonical,
Insufficient, Overflow, SupplyCapExceeded, Unauthorized };` exactly.

FR1.2 Define `pub const Balance = struct { authority: Key, world: u64, amount: u64,
nonce: u64 }` and `pub const Mint = struct { world: u64, authority: Key, supply: u64,
cap: u64 }`, reusing `ledger_world.Key`.

FR1.3 Implement the `MGTB` Balance byte layout exactly as the design Data Models table:
magic `"MGTB"` at 0–3, version `1` at 4, reserved `0` at 5, reserved `u16 = 0` at 6–7,
`world u64` at 8–15, `authority Key` at 16–47, `amount u64` at 48–55; total
`balance_size = 56`.

FR1.4 Implement the `MGTM` Mint byte layout exactly as the design Data Models table:
magic `"MGTM"` at 0–3, version `1` at 4, reserved `0` at 5, reserved `u16 = 0` at 6–7,
`world u64` at 8–15, `authority Key` at 16–47, `supply u64` at 48–55, `cap u64` at
56–63; total `mint_size = 64`. (See Assumption A1 regarding the design's signature-block
`mint_size = 56` typo.)

FR1.5 Provide `decodeBalanceInto(input: []const u8, out: *Balance) Error!void` and
`decodeMintInto(input: []const u8, out: *Mint) Error!void`. Decode rejects wrong length
(`InvalidLength`), wrong magic or version (`InvalidHeader`), and any nonzero reserved
byte (`NonCanonical`).

FR1.6 Provide `encodeBalance(b: Balance) [balance_size]u8` and `encodeMint(m: Mint)
[mint_size]u8` producing byte-exact canonical records with zeroed reserved bytes.

FR1.7 Provide `transfer(from: *Balance, to: *Balance, amount: u64, signer: *const Key)
Error!void` which, before any mutation, checks: `signer == from.authority` else
`Unauthorized`; `amount <= from.amount` else `Insufficient`; `to.amount + amount` does
not overflow `u64` else `Overflow`. On success it debits `from.amount` and credits
`to.amount` by the same `amount` (supply conserved).

FR1.8 Provide `mintTo(mint: *Mint, to: *Balance, amount: u64, signer: *const Key)
Error!void` which, before any mutation, checks: `signer == mint.authority` else
`Unauthorized`; `mint.supply + amount` does not overflow `u64` else `Overflow`;
`mint.supply + amount <= mint.cap` else `SupplyCapExceeded`; and (defensively) that the
recipient credit does not overflow. On success it increases `mint.supply` and
`to.amount` by `amount`.

FR1.9 Any rejected `transfer` or `mintTo` leaves every supplied record byte-for-byte
unchanged (no partial mutation).

### FR2 — `mesh_wire` module (`src/game/mesh_wire.sig`)

FR2.1 Define `pub const Error = error{ InvalidLength, InvalidVersion, NonCanonical,
TooManyTransitions };` exactly.

FR2.2 Define `GossipHeader = struct { world: u64, region: u32, sender: Key, nonce: u64,
kind: u8 }` and `BatchHeader = struct { world: u64, interval: u64, base_slot: u64,
count: u16 }`, consistent with the design signature block.

FR2.3 Implement the `MGGP` gossip layout exactly per the design table: magic `"MGGP"`
0–3, version `1` at 4 (`InvalidVersion` otherwise), reserved `0` at 5 (`NonCanonical`
otherwise), reserved `u16 = 0` at 6–7, `world u64` 8–15, `region u32` 16–19, `nonce
u64` 20–27, `sender Key` 28–59, 60-byte `action` at 60–119, 64-byte `signature` at
120–183; total `gossip_size = 184`. The 60-byte action region holds canonical
`action_wire` bytes reused verbatim (not re-serialized by `mesh_wire`).

FR2.4 Provide `encodeGossip(h, action: [action_wire.size]u8, sig: [64]u8)
[gossip_size]u8` and `decodeGossipInto(input, out: *GossipHeader, action_out:
*[action_wire.size]u8, sig_out: *[64]u8) Error!void`. Decode copies the action and
signature bytes out verbatim without verifying the signature (verification is a caller
concern).

FR2.5 Implement the `MGCK` checkpoint-batch header layout per the design table: magic
`"MGCK"` 0–3, version `1` at 4, reserved `0` at 5, `count u16` at 6–7, `world u64`
8–15, `interval u64` 16–23, `base_slot u64` 24–31, followed by `count` transition
entries of 156 bytes each (`sender Key` 32 + 60-byte action + 64-byte signature) at
offset 32. Provide `encodeBatchHeader(h: BatchHeader) [batch_header_size]u8` and
`decodeBatchHeaderInto(input, out: *BatchHeader) Error!void`.

FR2.6 Decode of a batch header enforces a transition-count cap; exceeding it yields
`TooManyTransitions`. Reserved/padding nonzero bytes yield `NonCanonical`; wrong length
yields `InvalidLength`; wrong version yields `InvalidVersion`.

### FR3 — `checkpoint_core` module (`src/game/checkpoint_core.sig`)

FR3.1 Define `pub const Verdict = enum { settle, conflict, replay, bad_signature };`.

FR3.2 Define `pub const RetryState = struct { attempts: u8 = 0, limit: u8 = 6 };`.

FR3.3 Provide `classify(rules: *const ledger_world.Rules, base_player: *const
ledger_world.Player, resources: *const ledger_world.ResourceViews, action: *const
ledger_world.Action, context: *const ledger_world.Context, sig_ok: bool) Verdict` that:
returns `bad_signature` when `sig_ok` is false; returns `replay` when `action.nonce !=
base_player.nonce`; otherwise mirrors `ledger_world.applyRefs` accept/reject over the
SAME rules and records — returning `settle` iff `applyRefs` would accept and `conflict`
iff `applyRefs` would reject (for any non-replay reason). `classify` performs no I/O and
mutates nothing it is handed as a base (it must not corrupt caller base records; see
Assumption A2 on how it evaluates `applyRefs` without side effects).

FR3.4 Provide `retainable(state: *RetryState) bool` that returns `true` while
`attempts < limit` and `false` after 6 failed checkpoints, consistent with the capped
retry discipline in `action_funding.RetrySchedule`.

### FR4 — `receipt_verifier` module (`src/game/receipt_verifier.sig`)

FR4.1 Define `pub const Error = error{ Unbound, WrongAction, AlreadyConsumed };` and
`pub const Receipt = struct { action_hash: [32]u8, bound: bool = false };`.

FR4.2 Provide `bind(r: *Receipt, callback_action_hash: *const [32]u8, expected: *const
[32]u8) Error!void` that succeeds only when `callback_action_hash` matches `expected`
(byte-for-byte); it returns `WrongAction` on mismatch and `AlreadyConsumed` when the
receipt is already `bound`. On success it records `action_hash` and sets `bound = true`.
(See Assumption A3 on the role of `Unbound`.)

FR4.3 The binding discipline mirrors `action_funding.Gate`: no callback self-authorizes;
an in-game effect is only valid once `bind` has succeeded against an expected authorized
action.

### FR5 — Property-based tests

FR5.1 Add test files under `tests/` following the existing `test_solana_*.sig` /
`test_ledger_game.sig` style (freestanding `main`, `check`/`rejects` helpers, assertion
counter, final `PASS` line), using the `sig_testing` harness. Each property test runs a
minimum of 100 iterations with a deterministic pseudo-random generator (no allocator, no
float).

FR5.2 Implement these design Correctness Properties, each as one labeled test
referencing its property number with a comment of the form
`Feature: distributed-mmorpg-infrastructure, Property {n}: {text}`:

- **P7 — Record round trip + NonCanonical rejection** for `MGTB`, `MGTM`, `MGGP`,
  `MGCK`: decode(encode(record)) == record; any nonzero reserved/padding byte or
  malformed header is rejected as `NonCanonical`/`InvalidHeader`/`InvalidVersion`.
- **P8 — Supply conservation**: a successful `transfer` leaves `from.amount +
  to.amount` unchanged.
- **P9 — No-negative-balance + overflow safety**: a `transfer` that would reduce the
  sender below zero (`amount > from.amount`) or overflow the recipient is rejected and
  both balances are unchanged. Generators must include near-`u64::MAX` amounts.
- **P10 — Mint authorization + supply cap**: supply increases by `amount` iff the signer
  matches `mint.authority`, the result does not exceed `cap`, and does not overflow;
  otherwise rejected with supply unchanged. The invariant `supply <= cap` holds across
  all mint sequences.
- **P11 — Custody authority**: a `transfer` is applied only if signed by the balance's
  recorded authority; a mismatched signer is rejected with both balances unchanged.
- **P2 — Signed-update round trip for MGGP bytes**: encoding then decoding a gossip
  message yields the original action bytes and signature bytes verbatim. (This test
  exercises the byte round trip; it does not perform Ed25519 verification, which is a
  caller concern per the design.)
- **P5 — Nonce monotonicity in classify**: `classify` accepts a transition only when
  `action.nonce == base_player.nonce` and returns `replay` for any nonce not equal to
  the player's current nonce. Generators must include duplicate and gapped nonce
  sequences.
- **P3 — Shared-rule no-divergence**: for all generated base states and actions,
  `classify` returns `settle` iff `ledger_world.applyRefs` accepts (model-based, with
  `applyRefs` as the reference), and `bad_signature`/`replay` map to the corresponding
  `applyRefs` rejection paths; mesh and on-chain cannot diverge.
- **P4 — Atomic rollback on rejection**: for every rejected `transfer`/`mintTo` (and the
  rejection paths exercised through `classify`), supplied record buffers are left
  byte-for-byte unchanged.
- **P6 — Checkpoint all-or-nothing integrity**: a batch settles iff every transition
  classifies as `settle`; if any one is `conflict`/`replay`/`bad_signature` the whole
  batch is rejected. (Driven at the `checkpoint_core` level over a generated sequence of
  transitions.)
- **P17 — Receipt binding**: an effect is valid only when `bind` succeeded against the
  expected action; a callback that cannot be bound (wrong action, or unbound) yields no
  valid binding.

FR5.3 Do not implement a property-testing framework from scratch; use the existing
`sig_testing` harness. Do not weaken, skip, or delete any existing test to make the gate
pass.

### FR6 — Build wiring

FR6.1 Add `ctx.addModule(...)` entries for `game_token`, `mesh_wire`, `checkpoint_core`,
and `receipt_verifier` alongside the existing `ledger_world`/`state_wire`/`action_wire`/
`action_funding` module registrations, keeping import names consistent with how
dependents will `@import` them.

FR6.2 Register the new property-test contracts under the existing `test-game` and/or
`test-solana` steps (via `addContract` as `test_ledger_game` is), with correct module
dependencies, so `sig build test-game` and `sig build test-solana` run them.

FR6.3 Keep imports layered correctly: all four modules are Layer 0 and must NOT import
any ZPM Layer 1 module (no `platform/*`, no `transport/*`). `game_token` depends only on
`ledger_world` (for `Key`) and may use `src/solana/le.sig` LE helpers. `mesh_wire`
depends on `action_wire` for the 60-byte action size/layout. `checkpoint_core` depends
on `ledger_world`. `receipt_verifier` depends on nothing beyond its own types (and
reuses the `action_funding` discipline conceptually).

FR6.4 Do NOT modify unrelated modules (no youtube/tls/http/botguard changes) and do not
touch modules outside the scope of this feature.

### FR7 — Validation gate and commit

FR7.1 From the ZPM checkout, run `sig build test-game` and `sig build test-solana`; both
must pass with the new assertions included. This gate is fail-closed: a non-passing gate
is a failure and must be reported honestly rather than faked.

FR7.2 If the toolchain needs fresh cache dirs (known Sig 0.6.2/0.6.3 cache issue), use
`--cache-dir .sig-cache/native-fresh --global-cache-dir .sig-cache/native-global` as
documented in MineGrind's `implementation-status.md`. Never delete existing
caches/outputs as cleanup.

FR7.3 Only after both gate commands pass, commit on the current
`feat/distributed-mmorpg-infra` branch with a descriptive message, staging the specific
new/changed files by name (not `git add -A`), and not committing unrelated stray files.
Do NOT open a pull request, do NOT create or switch branches, do NOT touch git config,
do NOT force-push.

## Non-Functional Requirements

NFR1 — **Layer 0 purity**: all four modules are integer-only, allocator-free, no heap,
no float, no std-coupling in Layer 0, and never import a Layer 1 module. On-chain
eligible code stays integer-only and allocator-free.

NFR2 — **Caller-owned buffers**: decode uses caller-supplied out-params; transitions
operate on caller-supplied records. No module allocates.

NFR3 — **Byte-exact canonical formats**: every record/wire format matches the design's
byte-layout tables exactly, little-endian, with reserved bytes zeroed on encode and
rejected when nonzero on decode.

NFR4 — **Determinism**: all logic is pure integer computation; identical inputs always
yield identical outputs, which is what lets `classify` match `applyRefs`.

NFR5 — **Sig 0.6.3 seed-array constant-pointer defect**: any PDA seed arrays introduced
must be fixed, caller-owned arrays, never a literal pointer inside a seed slice. (These
four modules are not expected to derive PDAs directly, but if a seed array is touched,
this constraint holds.)

NFR6 — **Honest status**: deliverable is DESIGNED / COMPILED-and-unit-tested Layer 0
code. Do not claim validator-tested status for any compiled artifact. Do not implement
or enable any disabled gate (public-network transport, external wallets, real ad
provider, DEX listing/redemption, real-money value).

## Acceptance Criteria

1. `src/game/game_token.sig` exists with the exact `Error` set, `Balance`/`Mint`
   structs, `decodeBalanceInto`/`decodeMintInto`, `encodeBalance`/`encodeMint`,
   `transfer`, and `mintTo`, with `balance_size == 56` and `mint_size == 64`.
2. `game_token.transfer` rejects with `Unauthorized` when `signer != from.authority`,
   `Insufficient` when `amount > from.amount`, and `Overflow` when the credit would
   overflow `u64`; on each rejection both balances are byte-for-byte unchanged.
3. `game_token.mintTo` rejects with `Unauthorized`, `Overflow`, and `SupplyCapExceeded`
   as specified; on each rejection the mint and recipient are byte-for-byte unchanged;
   on success `supply` and recipient `amount` increase by exactly `amount`.
4. A successful `transfer` conserves `from.amount + to.amount` (supply conservation).
5. `src/game/mesh_wire.sig` exists with the exact `Error` set, `GossipHeader`/
   `BatchHeader` structs, `encodeGossip`/`decodeGossipInto`, and `encodeBatchHeader`/
   `decodeBatchHeaderInto`, with `gossip_size == 184` and the `MGCK` header/transition
   layout per the design. The gossip codec round-trips action bytes and signature bytes
   verbatim without verifying the signature.
6. `mesh_wire` decode rejects wrong length (`InvalidLength`), wrong version
   (`InvalidVersion`), nonzero reserved bytes (`NonCanonical`), and over-cap transition
   counts (`TooManyTransitions`).
7. `src/game/checkpoint_core.sig` exists with `Verdict { settle, conflict, replay,
   bad_signature }`, `RetryState { attempts, limit = 6 }`, `classify(...)`, and
   `retainable(...)`. `classify` returns `bad_signature` when `sig_ok` is false,
   `replay` when `action.nonce != base_player.nonce`, and otherwise returns `settle` iff
   `ledger_world.applyRefs` accepts and `conflict` otherwise.
8. `retainable` returns `false` after 6 failed checkpoints (when `attempts >= limit`).
9. `src/game/receipt_verifier.sig` exists with `Error { Unbound, WrongAction,
   AlreadyConsumed }`, `Receipt { action_hash: [32]u8, bound: bool = false }`, and
   `bind(...)`. `bind` succeeds only when the callback hash matches `expected`, returns
   `WrongAction` on mismatch, and `AlreadyConsumed` when already bound.
10. Property-based tests exist implementing P2, P3, P4, P5, P6, P7, P8, P9, P10, P11,
    and P17, each labeled with its property number, each running at least 100 iterations
    using the `sig_testing` harness.
11. All four modules and all new test contracts are wired into `build.sig` so that
    `sig build test-game` and `sig build test-solana` compile and execute them.
12. No Layer 0 module imports any ZPM Layer 1 module.
13. `sig build test-game` and `sig build test-solana` both pass with the new assertions
    included, and no existing test was weakened, skipped, or deleted.
14. No unrelated modules were modified (no youtube/tls/http/botguard changes).
15. After the gate passes, the work is committed on `feat/distributed-mmorpg-infra` with
    specific files staged by name and a descriptive message; no PR is opened, no branch
    is created or switched, git config is untouched, and no force-push occurs.

## Assumptions

- **A1 (`mint_size` discrepancy):** The design's `game_token` signature block says
  `encodeMint ... [mint_size]u8 // mint_size = 56`, but the `MGTM` Data Models table and
  the run's task statement both specify a 64-byte record (`cap u64` at offset 56–63,
  total 64). The 64-byte layout is treated as authoritative; `mint_size = 56` in the
  signature block is treated as a typo. The design review should confirm this.
- **A2 (`classify` side-effect freedom):** The design describes `classify` as mirroring
  `applyRefs` accept/reject with no I/O. Because `applyRefs` mutates the player/resource
  records it is handed on acceptance, `classify` must evaluate the decision without
  corrupting the caller's authoritative base records — e.g. by applying to local copies
  of the player and resource views and discarding the result, returning only the
  `Verdict`. The signatures take `*const` base pointers, consistent with
  copy-then-evaluate. The design review should confirm this is the intended contract.
- **A3 (`Unbound` role):** `receipt_verifier.Error` includes `Unbound`, but the design's
  `bind` only clearly produces `WrongAction` and `AlreadyConsumed`. `Unbound` is assumed
  to be returned by a consume/check path (or by `bind` when `expected` is a zero/sentinel
  "no authorized action" hash), representing "no action was ever bound." The minimal
  implementation keeps `Unbound` in the error set and uses it for the
  not-yet-bound/consume-before-bind condition. The design review should confirm the
  precise trigger.
- **A4 (test step placement):** Property tests covering token/record/checkpoint/receipt
  logic are game-domain and will be wired under `test-game` (alongside
  `test_ledger_game`); `test-solana` already runs the Layer 0 solana primitives. Both
  gate commands are run regardless. The design review should confirm whether any test
  belongs under `test-solana` specifically.
- **A5 (`MGCK` transition cap):** The design marks `TooManyTransitions` but does not fix
  the numeric cap. A concrete compile-time cap (e.g. a `max_transitions` constant sized
  so a batch fits a bounded buffer) will be chosen in the design step; the requirement
  is only that a cap exists and is enforced on decode.
- **A6 (LE helper choice):** The new codecs may use `src/solana/le.sig` helpers or
  mirror the private `put`/`get` helpers already duplicated in `state_wire`/
  `action_wire`; either is acceptable as long as output is byte-exact little-endian.
  Preference is to reuse `solana_le` to avoid a third copy, pending design confirmation
  that importing `solana_le` keeps the module Layer 0 (it does — `le.sig` is a Layer 0
  solana primitive with no platform deps).

## Out of Scope

- Layer 1 `mesh_transport` (QUIC gossip, discovery, handshake) and any network transport.
- The MineGrind project-layer orchestration modules (`node_app`,
  `checkpoint_authority`, `region_content`, `token_content`, expanded `program_logic`).
- `state_wire` extensions (`MGRG` Region record, `MGPL` v2) and Properties 13, 14, 15,
  16 (Region capacity/derivation, backward-compat subset, Layer-0 isolation static
  scan) — not part of this run's four modules.
- Properties 1 (full Ed25519 signature-verify-before-apply) and 12 (convertibility-gate
  enablement) — these belong to transport/project layers not built here.
- Enabling any gated capability: public-network transport, external wallets, real ad
  provider integration, DEX listing/redemption, real-money convertibility.
- Opening a pull request, creating/switching branches, modifying git config, or
  force-pushing.
- Any claim of validator-tested status; no Agave validator run is part of this step.
