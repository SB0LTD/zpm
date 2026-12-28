# Technical Design: ZPM Layer 0 Foundation Modules (distributed-mmorpg-infrastructure)

## Overview

This design specifies the implementation of four pure, Layer 0 ZPM modules that the
MineGrind distributed-MMORPG design marks as `[DESIGNED]` building blocks —
`game_token`, `mesh_wire`, `checkpoint_core`, and `receipt_verifier` — plus the
property-based test suite that proves the design's integer-invariant Correctness
Properties. All work lands in the ZPM checkout at `c:\Just-Things\Projects\sb0\zpm` on the
already-checked-out branch `feat/distributed-mmorpg-infra`. The authoritative byte
layouts, signatures, and property definitions come from the sibling MineGrind spec
(`...\minegrind\.kiro\specs\distributed-mmorpg-infrastructure\design.md` and
`requirements.md`), which this design implements verbatim.

The guiding principles, taken directly from the observed ZPM codebase and the workspace
`AGENTS.md`, are: **Layer 0 purity** (integer-only, allocator-free, no heap, no float, no
`std` coupling in module bodies, and never importing a Layer 1 module); **caller-owned
buffers** (decode writes into caller `out` params, transitions mutate caller-supplied
records, nothing is allocated); **byte-exact canonical formats** (little-endian, reserved
bytes zeroed on encode and rejected when nonzero on decode); and **determinism** (pure
integer computation so `checkpoint_core.classify` provably matches
`ledger_world.applyRefs`). The deliverable is DESIGNED / COMPILED-and-unit-tested Layer 0
code only — no disabled gate is implemented or enabled, and no artifact is described as
validator-tested.

The implementation follows the exact shape of the three closest existing modules:
`state_wire.sig` (record header convention, `put`/`get` LE helpers, `NonCanonical`
rejection, `decodeXInto` caller-owned forms), `action_wire.sig` (60-byte canonical action,
reused verbatim), and `action_funding.sig` (the `Gate` consent state machine whose
discipline `receipt_verifier` mirrors). The test suite follows `tests/test_ledger_game.sig`
exactly: a `main(init: std.process.Init)` entry, an `assertions` counter, `check(bool)` /
`rejects(expected, result)` helpers, and a final `PASS: {d} assertions` line printed to
stdout.

## Technology stack (locked)

- **Language / compiler:** Sig 0.6.3 (the `sig` toolchain already in the checkout). No
  other language is introduced.
- **Build system:** the bounded `sig_build` API in `build.sig` (`ctx.addModule`,
  `ctx.addImport` via the `wire` helper, `addContract` for runnable test contracts). The
  transitional `build.zig` is not touched.
- **Test harness:** the existing ZPM `sig_testing` module (`src/core/sig_testing.sig`),
  consumed as an imported module. No property-testing framework is written from scratch.
- **LE primitives:** `src/solana/le.sig` (`solana_le`: `putLe`/`getLe`/`readU64`), a Layer 0
  Solana primitive with no platform dependency — reused to avoid a third copy of the LE
  helpers (resolves requirements Assumption A6). `state_wire`/`action_wire` keep their
  private `put`/`get` copies; new code imports `solana_le` instead.
- **Reused types:** `ledger_world.Key`, `ledger_world.Rules`, `ledger_world.Player`,
  `ledger_world.Node`, `ledger_world.Monster`, `ledger_world.Action`,
  `ledger_world.Context`, `ledger_world.ResourceViews`, `ledger_world.applyRefs`,
  `ledger_world.sameKey`; `action_wire.size` (= 60) and the 60-byte action bytes.

All four modules live under `src/game/` (confirmed: `ledger_world.sig`, `state_wire.sig`,
`action_wire.sig`, `action_funding.sig` are all there — not `src/solana/`). New files:
`src/game/game_token.sig`, `src/game/mesh_wire.sig`, `src/game/checkpoint_core.sig`,
`src/game/receipt_verifier.sig`. New test files: `tests/test_game_token.sig`,
`tests/test_mesh_wire.sig`, `tests/test_checkpoint_core.sig`,
`tests/test_receipt_verifier.sig`.

## Module 1 — `game_token` (`src/game/game_token.sig`)

### Dependencies and layering

Imports only `ledger_world` (for `Key`) and `solana_le` (LE helpers). Both are Layer 0.
No Layer 1 import. In `build.sig` this registers as a module with two wired imports.

### Types and constants

```
const game = @import("ledger_world");
const le = @import("solana_le");

pub const Key = game.Key;                              // [32]u8, re-exported for callers
pub const balance_size = 56;
pub const mint_size = 64;                              // 64, not 56 (resolves A1 below)

pub const Error = error{ InvalidLength, InvalidHeader, NonCanonical,
                         Insufficient, Overflow, SupplyCapExceeded, Unauthorized };

pub const Balance = struct { authority: Key, world: u64, amount: u64, nonce: u64 };
pub const Mint    = struct { world: u64, authority: Key, supply: u64, cap: u64 };
```

**Resolution of requirements Assumption A1 (`mint_size`).** The design's `game_token`
signature block comment says `mint_size = 56`, but the `MGTM` Data Models table defines a
`cap u64` field at offset 56–63 for a 64-byte record, and the run's task statement also
specifies 64 bytes. The 64-byte layout is authoritative; the signature-block comment is a
typo. `mint_size = 64` is used. This is the only point where the two parts of the design
disagree, and the Data Models table (the normative layout source) wins.

Note the `Balance.nonce` field: it exists in the struct per the requirements FR1.2 but is
**not** part of the 56-byte `MGTB` wire record (the Data Models table ends `MGTB` at
offset 56 with `amount` as the last field). `encodeBalance`/`decodeBalanceInto` therefore
set `nonce = 0` on decode and ignore it on encode; it is reserved for a future `MGTB` v2
and is not serialized in v1. This keeps the struct shape the requirements ask for while
keeping the wire record byte-exact at 56 bytes. (See Edge cases.)

### Byte layouts (little-endian, caller-owned)

`MGTB` Balance (56 bytes):

| Offset | Size | Field | Notes |
|-------:|-----:|-------|-------|
| 0 | 4 | magic `"MGTB"` | `InvalidHeader` on mismatch |
| 4 | 1 | version `= 1` | `InvalidHeader` otherwise |
| 5 | 1 | reserved `= 0` | `NonCanonical` if nonzero |
| 6 | 2 | reserved `u16 = 0` | `NonCanonical` if nonzero |
| 8 | 8 | world `u64` | |
| 16 | 32 | authority `Key` | |
| 48 | 8 | amount `u64` | |

`MGTM` Mint (64 bytes):

| Offset | Size | Field | Notes |
|-------:|-----:|-------|-------|
| 0 | 4 | magic `"MGTM"` | `InvalidHeader` on mismatch |
| 4 | 1 | version `= 1` | `InvalidHeader` otherwise |
| 5 | 1 | reserved `= 0` | `NonCanonical` if nonzero |
| 6 | 2 | reserved `u16 = 0` | `NonCanonical` if nonzero |
| 8 | 8 | world `u64` | |
| 16 | 32 | authority `Key` | |
| 48 | 8 | supply `u64` | |
| 56 | 8 | cap `u64` | |

### API

```
pub fn decodeBalanceInto(input: []const u8, out: *Balance) Error!void;
pub fn decodeMintInto(input: []const u8, out: *Mint) Error!void;
pub fn encodeBalance(b: Balance) [balance_size]u8;
pub fn encodeMint(m: Mint) [mint_size]u8;
pub fn transfer(from: *Balance, to: *Balance, amount: u64, signer: *const Key) Error!void;
pub fn mintTo(mint: *Mint, to: *Balance, amount: u64, signer: *const Key) Error!void;
```

A private `header(input, length, magic) Error!void` helper mirrors `state_wire.header`:
checks `input.len == length` (else `InvalidLength`), magic bytes and `input[4] == 1` (else
`InvalidHeader`), and `input[5] == 0` (else `NonCanonical`). Decode functions additionally
check the `u16` reserved field at offset 6–7 is zero (else `NonCanonical`) before reading
payload fields with `le.getLe`. Encode zeroes the whole buffer first (`@splat(0)`), writes
magic, sets version `1`, and writes fields with `le.putLe`, leaving reserved bytes zero.

### Transition semantics (order of checks is normative — all before any mutation)

`transfer(from, to, amount, signer)`:
1. `if (!game.sameKey(from.authority, signer.*)) return error.Unauthorized;`
2. `if (amount > from.amount) return error.Insufficient;`
3. `if (to.amount > 0xffffffffffffffff - amount) return error.Overflow;`
4. Only now mutate: `from.amount -= amount; to.amount += amount;`

Because the debited and credited quantities are the identical `amount`, `from.amount +
to.amount` is invariant across any accepted transfer (supply conservation, P8). Steps
1–3 run before step 4, so any rejection leaves both records byte-for-byte unchanged (P4,
P9, P11).

`mintTo(mint, to, amount, signer)`:
1. `if (!game.sameKey(mint.authority, signer.*)) return error.Unauthorized;`
2. `if (mint.supply > 0xffffffffffffffff - amount) return error.Overflow;`
3. `if (mint.supply + amount > mint.cap) return error.SupplyCapExceeded;`
4. `if (to.amount > 0xffffffffffffffff - amount) return error.Overflow;` (defensive
   recipient-credit overflow)
5. Only now mutate: `mint.supply += amount; to.amount += amount;`

The `supply <= cap` invariant holds after every accepted mint because step 3 rejects any
mint whose result would exceed `cap` (P10). All checks precede mutation (P4). The
`mint.supply + amount` in step 3 cannot itself overflow because step 2 already proved
`mint.supply + amount <= u64::MAX`.

### Edge cases

- `amount == 0`: a zero transfer/mint passes all checks and is a no-op mutation
  (`from.amount -= 0`), which still conserves supply and preserves `supply <= cap`. This is
  acceptable and the tests treat it as a valid (trivial) transition.
- Self-transfer (`from == to` by value): the API takes two distinct pointers; callers that
  alias the same `*Balance` for both would double-apply. The contract (matching
  `ledger_world`'s caller-identity discipline) is that account identity/aliasing is a host
  concern; the module operates on the two records it is handed. Tests use distinct records.
- `Balance.nonce` is never serialized in `MGTB` v1 (see Types). Round-trip tests compare
  the serialized fields (`authority`, `world`, `amount`) and assert decode yields
  `nonce == 0`.

## Module 2 — `mesh_wire` (`src/game/mesh_wire.sig`)

### Dependencies and layering

Imports `action_wire` (for `action_wire.size` = 60 and to document that the 60-byte region
is reused verbatim) and `ledger_world` (for `Key`), plus `solana_le`. All Layer 0.
`mesh_wire` does **not** re-serialize actions; it copies the 60 action bytes as an opaque
block, so it needs only the size constant from `action_wire`.

### Types and constants

```
const game = @import("ledger_world");
const aw = @import("action_wire");
const le = @import("solana_le");

pub const Key = game.Key;
pub const action_size = aw.size;                 // 60
pub const sig_size = 64;
pub const gossip_size = 184;
pub const batch_header_size = 32;
pub const transition_size = 156;                 // Key(32) + action(60) + sig(64)
pub const max_transitions = 64;                  // compile-time cap (resolves A5)

pub const Error = error{ InvalidLength, InvalidVersion, NonCanonical, TooManyTransitions };

pub const GossipHeader = struct { world: u64, region: u32, sender: Key, nonce: u64, kind: u8 };
pub const BatchHeader  = struct { world: u64, interval: u64, base_slot: u64, count: u16 };
```

**Resolution of requirements Assumption A5 (transition cap).** The design marks
`TooManyTransitions` but leaves the numeric cap open. A compile-time constant
`max_transitions = 64` is chosen: 64 transitions × 156 bytes = 9,984 bytes of transition
payload, which comfortably fits a bounded single-datagram-ish buffer and matches the
"bounded sequence" wording in the design's `MGCK` table. `decodeBatchHeaderInto` rejects
`count > max_transitions` with `TooManyTransitions`. The value is a module constant so a
future tuning is a one-line change; the requirement is only that a cap exists and is
enforced.

### Byte layouts

`MGGP` gossip (184 bytes). Note the `kind` field of `GossipHeader` is not a distinct wire
byte in the design table — the gossip kind is carried inside the embedded `action` bytes
(`action[1]` is the action kind). `GossipHeader.kind` is populated on decode from
`action_out[1]` (the canonical action kind) and ignored on encode (the caller passes the
action block, which already carries the kind). This keeps the 184-byte layout exactly as
the design table specifies without adding a byte.

| Offset | Size | Field | Notes |
|-------:|-----:|-------|-------|
| 0 | 4 | magic `"MGGP"` | `InvalidLength`/magic-mismatch handling below |
| 4 | 1 | version `= 1` | `InvalidVersion` otherwise |
| 5 | 1 | reserved `= 0` | `NonCanonical` if nonzero |
| 6 | 2 | reserved `u16 = 0` | `NonCanonical` if nonzero |
| 8 | 8 | world `u64` | |
| 16 | 4 | region `u32` | |
| 20 | 8 | nonce `u64` | |
| 28 | 32 | sender `Key` | |
| 60 | 60 | action | canonical `action_wire` bytes, copied verbatim |
| 120 | 64 | signature | carried, **not** verified here |

`MGCK` batch header (32 bytes) + `count` × 156-byte transitions:

| Offset | Size | Field | Notes |
|-------:|-----:|-------|-------|
| 0 | 4 | magic `"MGCK"` | |
| 4 | 1 | version `= 1` | `InvalidVersion` otherwise |
| 5 | 1 | reserved `= 0` | `NonCanonical` if nonzero |
| 6 | 2 | count `u16` | `TooManyTransitions` if `> max_transitions` |
| 8 | 8 | world `u64` | |
| 16 | 8 | interval `u64` | |
| 24 | 8 | base_slot `u64` | |
| 32 | … | transitions | `count` × { sender `Key` 32 + action 60 + sig 64 } |

Note the `MGCK` header has **no** separate reserved `u16` at offset 6–7: offset 6–7 holds
`count` (per the design table). The only reserved byte in `MGCK` is offset 5. This differs
from `MGGP`/`MGTB`/`MGTM` and is faithfully reproduced from the design.

### API

```
pub fn encodeGossip(h: GossipHeader, action: [action_size]u8, sig: [sig_size]u8) [gossip_size]u8;
pub fn decodeGossipInto(input: []const u8, out: *GossipHeader,
                        action_out: *[action_size]u8, sig_out: *[sig_size]u8) Error!void;
pub fn encodeBatchHeader(h: BatchHeader) [batch_header_size]u8;
pub fn decodeBatchHeaderInto(input: []const u8, out: *BatchHeader) Error!void;
```

`decodeGossipInto` validates length (`== gossip_size` else `InvalidLength`), magic (checked
and treated as `NonCanonical` if the length is right but bytes are wrong — matching the
design's rejection family; version mismatch at offset 4 is `InvalidVersion`), reserved
bytes at 5 and 6–7 (`NonCanonical`), then `@memcpy`-es the 60 action bytes into
`action_out` and the 64 signature bytes into `sig_out` **without** inspecting them (no
Ed25519; verification is a caller concern). `out.kind` is set from `action_out[1]`.

`decodeBatchHeaderInto` validates length is **at least** `batch_header_size` and exactly
`batch_header_size + count * transition_size` once `count` is read (else `InvalidLength`),
version (`InvalidVersion`), reserved byte 5 (`NonCanonical`), and `count <= max_transitions`
(else `TooManyTransitions`). It fills `out` and leaves transition parsing to the caller
(the authority iterates fixed-stride 156-byte entries). Because `count` governs the total
length, the length check is: read bytes 0–31 for the header, require `input.len >= 32`,
read `count`, then require `input.len == 32 + count*156`.

### Edge cases

- `count == 0`: a header-only batch (32 bytes, no transitions) is valid and decodes with
  `count = 0`. The all-or-nothing property treats an empty batch as vacuously settling (no
  transition fails); `checkpoint_core` tests cover this.
- Magic mismatch with correct length: reported as `NonCanonical` (there is no dedicated
  `InvalidHeader` in the `mesh_wire` error set, unlike `game_token`). This matches the
  design's `mesh_wire.Error` set exactly (`InvalidLength, InvalidVersion, NonCanonical,
  TooManyTransitions`).

## Module 3 — `checkpoint_core` (`src/game/checkpoint_core.sig`)

### Dependencies and layering

Imports only `ledger_world`. Layer 0. No codec dependency — it operates on decoded records
the caller supplies.

### Types

```
const game = @import("ledger_world");

pub const Verdict = enum { settle, conflict, replay, bad_signature };
pub const RetryState = struct { attempts: u8 = 0, limit: u8 = 6 };
```

### API

```
pub fn classify(rules: *const game.Rules,
                base_player: *const game.Player,
                resources: *const game.ResourceViews,
                action: *const game.Action,
                context: *const game.Context,
                sig_ok: bool) Verdict;

pub fn retainable(state: *RetryState) bool;
```

### `classify` semantics — mirrors `applyRefs` with no side effects

**Resolution of requirements Assumption A2 (side-effect freedom).** `applyRefs` mutates the
`*Player` and the `nodes`/`monsters` slices it is handed on acceptance. `classify` must
return a `Verdict` without corrupting the caller's authoritative base records. The chosen
mechanism is **copy-then-evaluate**: `classify` takes `*const` base pointers (matching the
design signature), copies the player into a local `var player_copy = base_player.*`, copies
the resource slices into fixed local buffers, builds a local `ResourceViews` over those
copies, and calls `applyRefs` against the copies. The caller's base records are never
written. This is sound because `applyRefs` is a pure integer function of its inputs
(determinism, NFR4), so the accept/reject decision on a faithful copy is identical to the
decision on the original.

Resource-copy sizing: `classify` copies into fixed local arrays
`var node_buf: [game_max_nodes]game.Node` and `var monster_buf: [game_max_monsters]game.Monster`
where `game_max_nodes`/`game_max_monsters` are module constants (chosen `= 64` each, large
enough for the design's bounded worlds; `rules.node_slots` defaults to 4). If
`resources.nodes.len` or `resources.monsters.len` exceeds the local buffer, `classify`
returns `conflict` (it cannot faithfully evaluate an oversized view, so it conservatively
rejects rather than reading out of bounds). Tests keep views within the cap.

Decision order (normative):
1. `if (!sig_ok) return .bad_signature;`
2. `if (action.nonce != base_player.nonce) return .replay;`
3. Copy player + resources into locals. If a view exceeds the local cap, `return .conflict`.
4. `if (applyRefs(rules, &player_copy, &local_views, action, context))` → `.settle`
   `else |_|` → `.conflict`.

This ordering reproduces the design's mapping exactly: `bad_signature` for a failed
signature, `replay` for a stale/gapped nonce (`applyRefs` itself would return
`error.Replay` for `action.nonce != player.nonce`, but `classify` surfaces it as the
distinct `replay` verdict first, which is why step 2 precedes step 4), and `settle`/
`conflict` for every other accept/reject. Because step 4 delegates to the *same*
`applyRefs` over the *same* records, `classify` returns `settle` iff `applyRefs` accepts —
the no-divergence guarantee (P3).

Interaction note for P3/P5: `applyRefs` rejects a nonce mismatch with `error.Replay`, so
for a non-`sig_ok` -false, nonce-mismatched action, both the "classify returns `replay`"
path (step 2) and "`applyRefs` would reject" agree — they are the same decision surfaced
under a more specific verdict name. The P3 test asserts `settle` ⇔ `applyRefs` accepts; the
P5 test asserts the `replay` verdict specifically for nonce ≠ player.nonce.

### `retainable` semantics

```
pub fn retainable(state: *RetryState) bool { return state.attempts < state.limit; }
```

Returns `true` while `attempts < limit` (default limit 6) and `false` once `attempts >=
limit`, i.e. after 6 failed checkpoints. `retainable` does not itself increment `attempts`;
the caller (project-layer `checkpoint_authority`) increments on each failed submission. This
matches the capped-retry discipline of `action_funding.RetrySchedule` (which likewise caps
and is driven by the caller). Tests drive `attempts` from 0 to 7 and assert the boundary at
6.

### Batch all-or-nothing (P6) — where it lives

`checkpoint_core` provides the per-transition `classify`; the all-or-nothing *batch*
decision is the trivial fold "a batch settles iff every transition classifies as `settle`."
Rather than add a batch-looping function that would need an allocated or capped transition
array in the module, the P6 property is driven in the test by iterating `classify` over a
generated transition sequence and asserting: batch-settles ⇔ every verdict is `.settle`.
This keeps `checkpoint_core` minimal and matches the design note that the authority (not the
Layer 0 core) owns batch assembly. (If a future need arises, a
`batchSettles(verdicts: []const Verdict) bool` pure helper can be added; it is not required
for this run and is left out to avoid speculative API.)

## Module 4 — `receipt_verifier` (`src/game/receipt_verifier.sig`)

### Dependencies and layering

Imports nothing beyond its own types. Layer 0. (It reuses the `action_funding.Gate`
*discipline* conceptually — no callback self-authorizes — but does not import
`action_funding`, keeping the dependency surface minimal as the requirements specify.)

### Types

```
pub const Error = error{ Unbound, WrongAction, AlreadyConsumed };
pub const Receipt = struct { action_hash: [32]u8 = @splat(0), bound: bool = false };
```

### API

```
pub fn bind(r: *Receipt, callback_action_hash: *const [32]u8, expected: *const [32]u8) Error!void;
pub fn consume(r: *const Receipt, action_hash: *const [32]u8) Error!void;
```

**Resolution of requirements Assumption A3 (`Unbound` role).** The design's `bind` clearly
produces `WrongAction` and `AlreadyConsumed`; `Unbound` needs a trigger. The chosen design
adds a small `consume(r, action_hash)` check path — the point at which an effect asks "is
this receipt bound to the action I am about to apply?" — which returns `Unbound` when
`r.bound == false` (no action was ever bound) and `WrongAction` when the bound hash does not
match the action being applied. This gives `Unbound` a precise, testable trigger
(consume-before-bind) while keeping `bind`'s own error set to `WrongAction` /
`AlreadyConsumed`, exactly as the design describes. `consume` performs no mutation; it is a
pure guard that the receipt-binding property (P17) exercises.

### Semantics

`bind(r, callback_action_hash, expected)` (checks before any mutation):
1. `if (r.bound) return error.AlreadyConsumed;`
2. `if (!eq32(callback_action_hash.*, expected.*)) return error.WrongAction;`
3. Only now mutate: `r.action_hash = callback_action_hash.*; r.bound = true;`

`consume(r, action_hash)`:
1. `if (!r.bound) return error.Unbound;`
2. `if (!eq32(r.action_hash, action_hash.*)) return error.WrongAction;`
3. success (no mutation) — the effect may proceed.

`eq32` is a private constant-shape byte comparison over `[32]u8` (same pattern as
`ledger_world.sameKey`, generalized to 32 bytes; it accumulates XOR differences and
compares to zero, avoiding early-exit timing variance — appropriate for hash-equality
discipline though not security-critical here).

The binding discipline mirrors `action_funding.Gate`: a callback that was never bound
(`consume` → `Unbound`) or bound to a different action (`WrongAction`) authorizes no effect;
only a `bind` that matched `expected`, followed by a `consume` against the same action,
clears the guard. No callback self-authorizes.

### Edge cases

- Double `bind`: second call returns `AlreadyConsumed`; the already-recorded `action_hash`
  is unchanged (rejection leaves the receipt untouched).
- Zero/sentinel `expected`: if a caller passes an all-zero `expected` meaning "no authorized
  action," any real callback hash mismatches and `bind` returns `WrongAction`; a zero
  callback would bind to the zero hash, but `consume` against a real action then returns
  `WrongAction`. Tests cover both the zero-sentinel and the normal paths.

## Build wiring (`build.sig`)

Four `ctx.addModule` registrations are added immediately after the existing
`action_funding` registration in the game block, each wired to its Layer 0 imports via the
`wire` helper (mirroring how `action_wire`/`state_wire` are wired to `ledger_world`):

```
const game_token = try ctx.addModule("game_token", "src/game/game_token.sig");
try wire(ctx, game_token, "ledger_world", "src/game/ledger_world.sig");
try wire(ctx, game_token, "solana_le", "src/solana/le.sig");

const mesh_wire = try ctx.addModule("mesh_wire", "src/game/mesh_wire.sig");
try wire(ctx, mesh_wire, "ledger_world", "src/game/ledger_world.sig");
try wire(ctx, mesh_wire, "action_wire", "src/game/action_wire.sig");
try wire(ctx, mesh_wire, "solana_le", "src/solana/le.sig");

const checkpoint_core = try ctx.addModule("checkpoint_core", "src/game/checkpoint_core.sig");
try wire(ctx, checkpoint_core, "ledger_world", "src/game/ledger_world.sig");

_ = try ctx.addModule("receipt_verifier", "src/game/receipt_verifier.sig");
```

(`game_token`, `mesh_wire`, and `checkpoint_core` are bound to `const` locals because they
each have one or more following `wire` calls; `receipt_verifier` has no imports so it stays
`_ = try ctx.addModule(...)`, matching how dep-free modules like `action_funding` are
registered.)

Four new test contracts are added to the existing `test-game` step (via `addContract`,
exactly like `contract-ledger-game`). These are game-domain tests and belong under
`test-game` (resolves requirements Assumption A4; `test-solana` keeps the Layer 0 solana
primitives). Both gate commands are run regardless.

```
_ = try addContract(ctx, test_game, "contract-game-token", "tests/test_game_token.sig", &.{
    importEntry("ledger_world", "src/game/ledger_world.sig"),
    importEntry("solana_le", "src/solana/le.sig"),
    importEntry("game_token", "src/game/game_token.sig"),
    importEntry("sig_testing", "src/core/sig_testing.sig"),
});
_ = try addContract(ctx, test_game, "contract-mesh-wire", "tests/test_mesh_wire.sig", &.{
    importEntry("ledger_world", "src/game/ledger_world.sig"),
    importEntry("action_wire", "src/game/action_wire.sig"),
    importEntry("solana_le", "src/solana/le.sig"),
    importEntry("mesh_wire", "src/game/mesh_wire.sig"),
    importEntry("sig_testing", "src/core/sig_testing.sig"),
});
_ = try addContract(ctx, test_game, "contract-checkpoint-core", "tests/test_checkpoint_core.sig", &.{
    importEntry("ledger_world", "src/game/ledger_world.sig"),
    importEntry("action_wire", "src/game/action_wire.sig"),
    importEntry("checkpoint_core", "src/game/checkpoint_core.sig"),
    importEntry("sig_testing", "src/core/sig_testing.sig"),
});
_ = try addContract(ctx, test_game, "contract-receipt-verifier", "tests/test_receipt_verifier.sig", &.{
    importEntry("receipt_verifier", "src/game/receipt_verifier.sig"),
    importEntry("sig_testing", "src/core/sig_testing.sig"),
});
```

The `sig_testing` module is already registered (`ctx.addModule("sig_testing", ...)`). The
`solana_le` module is registered first in the build (`"solana_le"` at the top of the core
block), so wiring it into the game modules is a name reference, not a re-registration. The
`addContract` helper already builds a runnable contract and attaches it to the aggregate via
`run-<name>`, so each new test runs under `sig build test-game` (and transitively under
`sig build test`). No unrelated module is touched (no youtube/tls/http/botguard edits).

## Property-based test design

Each test file follows `tests/test_ledger_game.sig`: `const std = @import("std")`, module
imports, a `var assertions: usize`, `check`/`rejects` helpers, a deterministic PRNG, a
`main(init: std.process.Init)` entry running each property's loop (≥ 100 iterations), and a
final `PASS: {d} assertions` line to stdout. No existing test is modified.

### Deterministic PRNG (no float, no allocator)

A tiny SplitMix64-style integer generator is defined locally in each test file (there is no
shared PRNG in the repo today; a local `fn nextU64(state: *u64) u64` keeps each test
self-contained and allocation-free):

```
fn nextU64(s: *u64) u64 {
    s.* +%= 0x9E3779B97F4A7C15;
    var z = s.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}
```

Seeded from a fixed constant so runs are reproducible. Helpers derive bounded values
(`nextU64 % range`), near-`u64::MAX` values (bias generation to include `0xffff...` ranges),
and random `[32]u8` keys. Each property loops `>= 100` times (the loop constant is `256` to
give margin).

### Test-to-property map

Each test is labeled with the exact comment form the design mandates:
`// Feature: distributed-mmorpg-infrastructure, Property {n}: {text}`.

`tests/test_game_token.sig`:
- **P7 (MGTB, MGTM round trip + rejection):** generate random `Balance`/`Mint`, encode,
  decode, assert field equality; then flip a reserved byte (offset 5, or 6–7) and assert
  `NonCanonical`; corrupt magic → `InvalidHeader`; truncate → `InvalidLength`.
- **P8 (supply conservation):** random `from`/`to`/`amount` with `amount <= from.amount` and
  no recipient overflow; assert `from.amount + to.amount` is invariant across the transfer.
- **P9 (no-negative + overflow):** generate `amount > from.amount` (assert `Insufficient`,
  both unchanged) and `to.amount` near `u64::MAX` with `amount` that overflows the credit
  (assert `Overflow`, both unchanged). Generators include near-`u64::MAX` amounts.
- **P10 (mint auth + cap):** random signer/authority (match and mismatch), random
  `supply`/`cap`/`amount`; assert supply rises by `amount` iff authorized, no overflow, and
  `supply + amount <= cap`; else rejected with supply unchanged; assert `supply <= cap`
  holds after each accepted mint across a multi-mint sequence.
- **P11 (custody authority):** random signer vs `from.authority`; transfer applies only on
  match, else `Unauthorized` with both balances unchanged.
- **P4 (atomic rollback, token slice):** for every rejected `transfer`/`mintTo` above,
  snapshot the record bytes (via `encodeBalance`/`encodeMint`) before and after and assert
  byte-for-byte equality.

`tests/test_mesh_wire.sig`:
- **P7 (MGGP, MGCK round trip + rejection):** random `GossipHeader` + random 60-byte action
  + random 64-byte sig; `encodeGossip` then `decodeGossipInto`; assert header fields, action
  bytes, and sig bytes equal; flip reserved → `NonCanonical`, bad version → `InvalidVersion`,
  wrong length → `InvalidLength`. For `MGCK`: random `BatchHeader` with `count <=
  max_transitions`, encode/decode header, assert fields; set `count > max_transitions` in a
  crafted buffer → `TooManyTransitions`; reserved byte 5 nonzero → `NonCanonical`.
- **P2 (signed-update round trip for MGGP bytes):** encode a gossip message carrying known
  action bytes and a known 64-byte signature block, decode, and assert the action bytes and
  signature bytes come back verbatim. The test comment states explicitly that this is the
  byte round trip and performs no Ed25519 verification (verification is a caller concern per
  the design).

`tests/test_checkpoint_core.sig`:
- **P3 (shared-rule no-divergence, model-based):** generate random `Rules`/`Player`/
  resource views/`Action`/`Context`; run `classify(..., sig_ok=true)` and independently run
  `applyRefs` on a *separate* copy; assert `classify == .settle` iff `applyRefs` accepted,
  and `classify == .conflict` iff `applyRefs` rejected for a non-replay reason. Generators
  cover the accept arm (valid move/mine/craft/attack/rest at `nonce == player.nonce`) and
  the reject arms.
- **P5 (nonce monotonicity):** generate nonce sequences with duplicates and gaps; assert
  `classify` returns `replay` for every `action.nonce != base_player.nonce` and only
  evaluates `applyRefs` when they are equal.
- **P6 (checkpoint all-or-nothing):** generate a sequence of transitions, classify each,
  compute "all settle"; assert the batch-settles boolean equals (every verdict ==
  `.settle`); include sequences with exactly one `conflict`/`replay`/`bad_signature` and
  assert the whole batch is rejected; include the empty sequence (vacuously settles).
- **P4 (atomic rollback via classify):** assert that after any `classify` call (settle or
  reject), the caller's base `Player` and resource slices are byte-for-byte unchanged
  (classify works on copies). Snapshot `state_wire.encodePlayer` bytes before/after is not
  needed since the module takes `*const`; instead the test holds a pre-call copy of the
  player and asserts equality after, proving no aliasing leak.
- **retainable boundary (AC8):** drive `RetryState.attempts` 0→7 and assert `retainable`
  flips to `false` at `attempts == 6`.
- **bad_signature arm:** `classify(..., sig_ok=false)` returns `.bad_signature` regardless of
  other inputs.

`tests/test_receipt_verifier.sig`:
- **P17 (receipt binding):** generate random `callback`/`expected` 32-byte hashes; `bind`
  succeeds iff they match (then `consume` against the same action succeeds); mismatch →
  `WrongAction`; second `bind` → `AlreadyConsumed`; `consume` before any `bind` → `Unbound`;
  `consume` with a different action after a successful bind → `WrongAction`. The test asserts
  an effect is "valid" only when a successful `bind` + matching `consume` both passed.

### What is unit- vs integration-testable

All eleven properties here are pure integer invariants and are **unit/property testable**
with no I/O, which is why they belong in this Layer 0 run. The design's remaining properties
(P1 Ed25519 verify, P12 convertibility gate, P13–P16 Region/compat/isolation) depend on
transport, project orchestration, or a static source scan and are explicitly out of scope
for this run (per the requirements Out of Scope). P16 (Layer-0 isolation) is enforced by the
existing CI layering grep, not by a `.sig` test here; this design keeps all four modules
import-clean (no `platform/*`, no `transport/*`) so that scan passes.

## Error handling summary

Every decode/transition path has a concrete, exhaustive closed error set matching the
design, and every failure is **recoverable at the caller** (the module returns an error
value; it never panics, allocates, or logs — logging is a caller/host concern at a higher
layer, consistent with Layer 0 purity). Specifically:

- `game_token.decode*`: `InvalidLength` (wrong buffer size), `InvalidHeader` (bad magic or
  version), `NonCanonical` (nonzero reserved). `transfer`: `Unauthorized`, `Insufficient`,
  `Overflow`. `mintTo`: `Unauthorized`, `Overflow`, `SupplyCapExceeded`. All checked before
  mutation; caller receives the error, records unchanged.
- `mesh_wire.decode*`: `InvalidLength`, `InvalidVersion`, `NonCanonical`,
  `TooManyTransitions`. No signature error — signatures are opaque bytes here.
- `checkpoint_core.classify`: total function returning a `Verdict` (no error union); the
  "failure" modes are the `conflict`/`replay`/`bad_signature` verdicts themselves. Oversized
  resource views degrade to `conflict` (conservative reject) rather than reading out of
  bounds.
- `receipt_verifier.bind`: `WrongAction`, `AlreadyConsumed`. `consume`: `Unbound`,
  `WrongAction`. Rejections leave the receipt unchanged.

External-input validation rules (all inputs are byte slices or caller records):
- Decode input length is validated first in every decoder (required, exact size, failure →
  `InvalidLength`).
- Header magic + version are validated before any payload read (failure → `InvalidHeader` /
  `InvalidVersion`).
- Reserved bytes are validated to be zero (failure → `NonCanonical`).
- `count` in `MGCK` is bounded by `max_transitions` (failure → `TooManyTransitions`) and
  governs the required total length.
- Transition amounts and supplies are bounded by explicit `u64` overflow checks before use.

## Invariant ownership

- **Supply conservation + `supply <= cap`:** owned by `game_token` (the only module that
  mutates balances/supply), enforced by pre-mutation checks. Verified by P8/P10.
- **Byte-exact canonical format:** owned by each codec module; reserved-byte zeroing on
  encode and rejection on decode. Verified by P7/P2.
- **No-divergence (mesh ⇔ on-chain):** owned by `checkpoint_core.classify` *because* it
  delegates to `ledger_world.applyRefs` rather than re-implementing rules — the invariant is
  structurally guaranteed, and P3 is the regression guard. The *rule* invariants
  (bounds/cooldown/etc.) remain owned by `ledger_world`, unchanged.
- **Nonce monotonicity:** owned jointly by `ledger_world.apply` (rejects
  `action.nonce != player.nonce`) and surfaced as the `replay` verdict by
  `checkpoint_core`. Verified by P5.
- **Atomic rollback:** owned by each mutating function via the check-before-mutate ordering.
  Verified by P4.
- **Receipt binding (no self-authorization):** owned by `receipt_verifier`; an effect is
  authorized only after `bind` + matching `consume`. Verified by P17.
- **Layer-0 isolation:** owned by the import graph (no Layer 1 import in any of the four
  files); enforced by the existing CI layering scan (P16, out of scope to re-test here).

## Honesty posture and constraints

This design produces DESIGNED / COMPILED-and-unit-tested Layer 0 code. It does **not**
implement or enable any disabled gate: no public-network transport, no external wallets, no
real ad provider (only the pure `receipt_verifier` binding logic, which is the testable
part — provider integration stays a separate gate), no DEX listing/redemption, no real-money
value. No artifact produced here is validator-tested; a compiled sBPF ELF is not a
validator-tested contract, and nothing in this run claims otherwise. All four modules stay
integer-only and allocator-free. The modules do not derive PDAs directly, but the NFR5
Sig 0.6.3 seed-array constant-pointer rule is noted: if any seed array were introduced it
would be a fixed caller-owned array, never a literal pointer inside a seed slice.

## Validation gate

From the ZPM checkout, `sig build test-game` and `sig build test-solana` must both pass with
the new assertions included; the gate is fail-closed. If the Sig 0.6.2/0.6.3 cache defect
surfaces, the run uses `--cache-dir .sig-cache/native-fresh --global-cache-dir
.sig-cache/native-global` as documented in MineGrind's `implementation-status.md`, and never
deletes existing caches/outputs as cleanup. No existing test is weakened, skipped, or
deleted. Only after both gates pass is the work committed on `feat/distributed-mmorpg-infra`
with specific files staged by name (the four `src/game/*.sig`, four `tests/test_*.sig`, and
`build.sig`), a descriptive message, no PR, no branch change, no git-config change, no
force-push.

## Design decisions requiring confirmation (resolved here, flagged for review)

These resolve the requirements' open assumptions; a design review may override any:

- **A1 → `mint_size = 64`** (Data Models table is authoritative over the signature-block
  typo). Chosen.
- **A2 → copy-then-evaluate** in `classify` (take `*const`, copy player + resource views
  into fixed local buffers, run `applyRefs` on copies). Chosen; sound by determinism.
- **A3 → `Unbound` triggered by a `consume`-before-`bind` guard path** added alongside
  `bind`. Chosen; gives `Unbound` a precise trigger without changing `bind`'s error set.
- **A4 → all four test contracts under `test-game`**; both gate commands run regardless.
  Chosen.
- **A5 → `max_transitions = 64`** compile-time cap for `MGCK` (64 × 156 = 9,984 payload
  bytes). Chosen; one-line retunable.
- **A6 → reuse `solana_le`** for LE in all three codecs (avoids a third copy of
  `put`/`get`; `le.sig` is Layer 0 with no platform deps, so Layer 0 purity holds). Chosen.

Additional implementation decision not in the assumptions: `GossipHeader.kind` and
`Balance.nonce` are struct fields the requirements name but that have no distinct byte in
the respective wire tables; both are derived/zeroed on decode and not independently
serialized, keeping the records byte-exact at 184 and 56 bytes. The design review should
confirm this reading of the (slightly over-specified) struct shapes against the (normative)
byte tables.
