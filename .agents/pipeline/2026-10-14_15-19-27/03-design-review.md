# Design Review: ZPM Layer 0 Foundation Modules (distributed-mmorpg-infrastructure)

Reviewed: `02-design.md` against `01-requirements.md`, with all claims about existing
code verified against the actual source in `c:\Just-Things\Projects\sb0\zpm`.

Verdict: **CHANGES_REQUESTED** (2 HIGH, 4 MEDIUM, 5 NIT).

The design is strong overall — the byte layouts, error sets, check-before-mutate
ordering, and the `applyRefs`-delegation strategy for `classify` are all faithful to the
requirements and the real source. The blocking findings are concrete gaps in the
`classify` copy-then-evaluate contract (resource view length and the resource-mutation
read-back) and an under-specified `mesh_wire` magic-mismatch rule, plus several
smaller specification gaps. None are architectural; all are fixable with the concrete
clarifications below.

---

## Findings

### 1. HIGH — `classify` local `ResourceViews` must preserve the original slice lengths, not the buffer capacity

Section "Module 3 — `checkpoint_core` → `classify` semantics" says `classify` copies the
resource slices "into fixed local arrays `var node_buf: [game_max_nodes]game.Node`" and
"builds a local `ResourceViews` over those copies." It does not state that the local
views must be re-sliced to the *original* `resources.nodes.len` / `resources.monsters.len`.

This matters because `ledger_world.apply` (verified in source) does bounds checks against
the slice length:

```
.mine => { if (action.target >= nodes.len) return error.InvalidAction; ... }
.attack => { if (action.target >= monsters.len) return error.InvalidAction; ... }
```

If the local view is built as `node_buf[0..]` (length 64) instead of
`node_buf[0..resources.nodes.len]`, an `action.target` that is out of range in the
caller's real view (e.g. target 10 against a 4-node view) would be *accepted* by
`classify` but *rejected* by `applyRefs` on-chain — a direct Property 3 (no-divergence)
violation, which is the whole point of the module.

CONCRETE FIX: specify that `classify` slices the local buffers to the exact source
lengths before constructing the local `ResourceViews`:

```
var node_buf: [game_max_nodes]game.Node = undefined;
var monster_buf: [game_max_monsters]game.Monster = undefined;
if (resources.nodes.len > node_buf.len or resources.monsters.len > monster_buf.len)
    return .conflict;
@memcpy(node_buf[0..resources.nodes.len], resources.nodes);
@memcpy(monster_buf[0..resources.monsters.len], resources.monsters);
var local_views: game.ResourceViews = .{
    .nodes = node_buf[0..resources.nodes.len],
    .monsters = monster_buf[0..resources.monsters.len],
};
```

### 2. HIGH — The P3 no-divergence test as described cannot observe resource-record divergence, only player/accept-reject divergence

Section "Property-based test design → `tests/test_checkpoint_core.sig` → P3" says the test
runs `classify(..., sig_ok=true)` and independently runs `applyRefs` on a separate copy,
then asserts "`classify == .settle` iff `applyRefs` accepted." Source Design Property 3
(verified in the MineGrind `design.md`) requires more: "when both accept they produce the
**identical resulting records**." Because `classify` discards its mutated copy and returns
only a `Verdict`, the test as written only checks the accept/reject bit, never that the
post-apply `nodes`/`monsters`/`player` bytes agree.

`apply` (verified) mutates `nodes[target]` (mine) and `monsters[target]` (attack) and the
player. If `classify`'s internal copy logic ever diverged (e.g. the length bug in finding
1, or a buffer-aliasing mistake), an accept/reject-only test would not catch it.

CONCRETE FIX: in the P3 test, after `classify` returns `.settle`, independently run
`applyRefs` on a second faithful copy of the SAME base and assert the resulting player
record and each touched node/monster are byte-for-byte equal to a reference. Since
`classify` does not expose its post-state, the practical form is: assert
`classify == .settle` ⇔ `applyRefs(copy)` returns (accept), AND separately assert that
`applyRefs` run twice on two identical copies yields identical records (the determinism
leg). Document that the "identical resulting records" clause is covered by `applyRefs`
determinism (NFR4) because `classify` delegates to the same function on a faithful copy —
and make the test assert that faithful-copy equality explicitly rather than leaving it
implicit.

### 3. MEDIUM — `mesh_wire` magic-mismatch handling is specified two different ways and relies on an error variant that may not fit the stated family

Section "Module 2 → API" says `decodeGossipInto` treats a wrong-magic-but-right-length
input as `NonCanonical` ("magic ... treated as `NonCanonical` if the length is right but
bytes are wrong"). The "Edge cases" subsection repeats this. But the `mesh_wire.Error` set
(FR2.1, confirmed in design) is `{ InvalidLength, InvalidVersion, NonCanonical,
TooManyTransitions }` — there is no `InvalidHeader`, so magic errors are folded into
`NonCanonical`. This is a deliberate choice, but it is *stated as fact without a decode
ordering*: if version is also checked and reported as `InvalidVersion`, the relative order
of the magic check and the version check determines which error a doubly-malformed buffer
returns, and the design never fixes that order. Tests that corrupt magic and version
together would be non-deterministic across implementations.

CONCRETE FIX: fix a normative check order for every `mesh_wire` decoder, e.g.:
`(1) length → InvalidLength; (2) magic bytes 0..4 → NonCanonical on mismatch;
(3) version byte 4 → InvalidVersion; (4) reserved bytes → NonCanonical; (5) count/cap →
TooManyTransitions`. State it once and have the tests assert exactly that precedence.

### 4. MEDIUM — `GossipHeader.kind` derivation from `action_out[1]` is under-specified for encode/round-trip equality

Section "Module 2 → Byte layouts" says `GossipHeader.kind` is "populated on decode from
`action_out[1]`" and "ignored on encode." The P7/P2 round-trip tests assert "header fields
... equal." But if the caller constructs a `GossipHeader` with an arbitrary `kind` and
passes a separate `action` block whose `action[1]` differs, then `decode(encode(h, action,
sig)).kind` will equal `action[1]`, NOT the original `h.kind`. A naive "assert all header
fields equal after round trip" will fail on `kind` whenever the test's generated `h.kind`
and generated `action[1]` disagree.

CONCRETE FIX: specify that the round-trip test either (a) excludes `kind` from the header
field-equality assertion and instead asserts `decoded.kind == action[1]`, or (b) always
constructs the test `GossipHeader.kind` to equal the generated `action[1]`. State which,
so the implementer does not write an assertion that fails on valid inputs. Recommend (a):
`kind` is a decode-derived convenience field, not an independent wire field.

### 5. MEDIUM — `game_max_nodes`/`game_max_monsters` caps are asserted to be "large enough" but their relationship to `rules.node_slots` and to the P3 generators is not pinned

Section "Module 3 → `classify` semantics" picks `game_max_nodes = game_max_monsters = 64`
and says `rules.node_slots` defaults to 4, implying 64 is ample. But `node_slots` is a
cooldown-count rule (verified: it is added to `context.slot`, it is NOT the node array
length), so it is unrelated to how many `Node`s a view may hold. The real constraint is
"the test never generates a view longer than 64." Nothing in the design ties the generator
bounds to this constant, so a future generator change could silently push views past the
cap and start returning spurious `.conflict`, masking real divergence.

CONCRETE FIX: state the invariant explicitly — "P3/P5/P6 generators produce
`nodes.len <= game_max_nodes` and `monsters.len <= game_max_monsters`" — and add one test
asserting that an oversized view deterministically yields `.conflict` (so the degrade path
is itself covered), decoupling the justification from the unrelated `node_slots` rule.

### 6. MEDIUM — `receipt_verifier` adds a public `consume` function that the requirements do not list; its interaction with Property 17 "effect is valid" needs the contract nailed down

The requirements (FR4.1–FR4.3, AC9) define only `bind` and the error set
`{ Unbound, WrongAction, AlreadyConsumed }`, and Assumption A3 explicitly asks the review
to confirm the precise `Unbound` trigger. The design resolves A3 by adding
`pub fn consume(r: *const Receipt, action_hash) Error!void`. That is a reasonable
resolution and does give `Unbound` a precise trigger, but it introduces public surface
area beyond the requirements, and the P17 test's notion of "an effect is valid only when
bind + matching consume both passed" is a design-introduced definition, not a requirement.

This is acceptable (A3 invited exactly this), but it must be stated as a confirmed
decision with a fixed contract, because `consume` taking `*const Receipt` (no mutation)
means a receipt can be consumed repeatedly — there is no single-use enforcement. If the
intent is "exactly one authorized action, once," repeated `consume` success may be wrong.

CONCRETE FIX: confirm in the design that `consume` is intentionally idempotent/read-only
(a pure guard, re-checkable), OR, if single-use is intended, change `consume` to take
`*Receipt` and flip a `consumed` flag returning `AlreadyConsumed` on the second call.
Given FR4.2 only describes `bind` setting `bound = true` and the design's edge-case text
("`consume` performs no mutation; it is a pure guard"), the idempotent-guard reading is
most consistent — state it explicitly and have P17 assert that two `consume` calls with
the correct action both succeed by design.

### 7. NIT — `Receipt.action_hash` default `= @splat(0)` deviates from FR4.1's "exactly"

FR4.1 specifies `Receipt = struct { action_hash: [32]u8, bound: bool = false }`. The design
writes `action_hash: [32]u8 = @splat(0)`. The added default is harmless (and arguably
nicer) but FR4.1 says "exactly."

CONCRETE FIX: either drop the default to match FR4.1 verbatim, or note the one-field
deviation in the design's "decisions" list so it is a recorded, intentional change rather
than a silent divergence.

### 8. NIT — Design never confirms the `@backingInt`/`@fromBackingInt` builtins used by `action_wire` are the ones `mesh_wire`/tests rely on for the embedded action kind

`mesh_wire` sets `GossipHeader.kind = action_out[1]` and tests generate random 60-byte
action blocks. The real `action_wire.decode` (verified) rejects `input[1] < 1 or > 5` as
`InvalidKind`, but `mesh_wire` by design does NOT decode the action — it copies bytes
verbatim. So a random `action[1]` of, say, 200 is a legal `mesh_wire` round trip but an
illegal `action_wire` action. The design is self-consistent (mesh carries opaque bytes),
but the P2/P7 generators should be told they may produce action bytes that `action_wire`
would reject, and that this is fine.

CONCRETE FIX: add one sentence to the mesh test description: "generated action blocks are
opaque 60-byte buffers and need not be valid `action_wire` actions; `mesh_wire` neither
decodes nor validates them."

### 9. NIT — Source `MGGP` table has an internal signature-coverage inconsistency the design inherits silently

In the MineGrind source `design.md`, the `MGGP` prose says the signature is "over bytes
`[0 .. 160)`" while the same section's table says "Ed25519 over `[0..120)`". The ZPM design
correctly sidesteps this (it carries the 64 signature bytes verbatim and verifies nothing),
so there is no implementation impact. But since the design cites the source table as
normative, it should note the inconsistency so a later signing/verification layer does not
pick the wrong coverage range.

CONCRETE FIX: add a one-line note: "The source MGGP section is internally inconsistent on
signature coverage (`[0..120)` vs `[0..160)`); `mesh_wire` is agnostic (bytes carried
verbatim). The coverage range is a transport/signing-layer decision, out of scope here."

### 10. NIT — P5 property text in the source ("strictly greater") differs from the implemented rule ("not equal"); the design should state why it follows the code

Source Property 5 says a nonce must be "strictly greater than the highest previously
accepted nonce." The real `ledger_world.apply` (verified) enforces `action.nonce !=
player.nonce` → `error.Replay`, and FR3.3 / the ZPM design mirror that as "replay when
`action.nonce != base_player.nonce`." The design is correct to follow the code (so that
`classify` matches `applyRefs`), but it never acknowledges the wording gap.

CONCRETE FIX: add a sentence to the `classify` section: "Property 5's 'strictly greater'
wording is satisfied by `apply`'s `nonce != player.nonce` check because `player.nonce`
increments by exactly 1 on each accept (verified in `apply`: `next.nonce += 1`), so the
only acceptable nonce is the current one; `classify` mirrors that exact rule."

### 11. NIT — The committed file list in the "Validation gate" section should match the build-wiring section exactly

The "Validation gate" section lists "the four `src/game/*.sig`, four `tests/test_*.sig`,
and `build.sig`" to stage. FR7.3/AC15 require staging specific files by name. The design's
own build-wiring section names each file; the commit section summarizes them. Fine, but to
prevent a `git add -A` slip, the design should enumerate the exact nine paths.

CONCRETE FIX: list the nine exact paths in the commit step:
`src/game/game_token.sig`, `src/game/mesh_wire.sig`, `src/game/checkpoint_core.sig`,
`src/game/receipt_verifier.sig`, `tests/test_game_token.sig`, `tests/test_mesh_wire.sig`,
`tests/test_checkpoint_core.sig`, `tests/test_receipt_verifier.sig`, `build.sig`.

---

## Verified Assumptions

These design claims were checked against the actual source and are CORRECT:

- **`src/game/` placement.** `ledger_world.sig`, `state_wire.sig`, `action_wire.sig`,
  `action_funding.sig` all exist under `src/game/` (verified). New modules belong there.
- **Record header convention.** `state_wire.header` (verified) checks
  `input.len != length → InvalidLength`, magic mismatch and `input[4] != 1 → InvalidHeader`,
  `input[5] != 0 → NonCanonical`; decoders additionally reject nonzero reserved
  `u16`/padding. The design's `game_token.header` helper mirrors this exactly.
- **LE helpers.** `src/solana/le.sig` exports `putLe`/`getLe`/`readU64` as pure Layer 0
  functions with no platform import (verified). Reusing `solana_le` keeps Layer 0 purity.
- **`ledger_world` surface.** `Key = [32]u8`, `Rules`, `Player`, `Node`, `Monster`,
  `Action`, `Context`, `ResourceViews`, `applyRefs`, `sameKey` all exist with the
  signatures the design uses (verified). `applyRefs(rules: *const, player: *, resources:
  *const, action: *const, context: *const) Error!void` matches the `classify` call shape.
- **`apply` mutates player + `nodes[target]` + `monsters[target]` on accept and leaves all
  records unchanged on any reject** (verified) — this is exactly what makes
  copy-then-evaluate (A2) necessary and sound; the pre-check-before-mutate ordering the
  design copies for `transfer`/`mintTo` matches `apply`'s own discipline.
- **`apply` nonce rule is `action.nonce != player.nonce → error.Replay`** (verified),
  matching the design's `classify` step-2 `replay` verdict.
- **`action_wire.size == 60`** and the 60-byte canonical action layout (verified); the
  design's reuse of the action block verbatim is correct.
- **`action_funding.Gate` + `RetrySchedule`** exist as the consent/capped-retry state
  machines the design cites as the discipline for `receipt_verifier` and `RetryState`
  (verified: `RetrySchedule.limit = 8`, caller-driven; `Gate` has no self-authorizing
  transition).
- **A1 (`mint_size`).** The source `MGTM` Data Models table defines `cap u64` at offset
  56–63 for a 64-byte record, while the signature block comment says `mint_size = 56`
  (both verified in the source `design.md`). The design's resolution to `mint_size = 64`
  (table is normative) is CORRECT.
- **A5 (transition cap).** The source `MGCK` table leaves the cap open ("TooManyTransitions
  if over cap"); choosing `max_transitions = 64` is a valid resolution.
- **A6 (LE reuse).** Confirmed `le.sig` is Layer 0; reuse is purity-safe.
- **Test harness.** `tests/test_ledger_game.sig` (verified) uses `main(init:
  std.process.Init)`, an `assertions` counter, `check`/`rejects` helpers, and a final
  `PASS: {d} assertions` line via `std.Io.File.stdout().writeStreamingAll(init.io, ...)`.
  The design's test shape matches. `src/core/sig_testing.sig` exports
  `expect`/`expectEqual`/`expectError` etc. (verified).
- **Build wiring.** `build.sig` (verified) has `test-game` and `test-solana` steps,
  registers `ledger_world`/`action_wire`/`state_wire`/`action_funding`, registers
  `solana_le` and `sig_testing` once at the top, and uses `ctx.addModule` + `wire` +
  `addContract(ctx, step, name, source, &.{importEntry(...)})`. The design's four new
  `addModule` + four `addContract` edits match the existing pattern exactly, and
  `receipt_verifier` as a dep-free `_ = try ctx.addModule(...)` matches how
  `action_funding`/`scene3d` are registered.
- **MGCK `count` at offset 6–7 (no reserved u16), unlike MGTB/MGTM/MGGP** — verified
  against the source `MGCK` table; the design reproduces this faithfully.
- **MGGP field order (region@16 u32, nonce@20 u64, sender@28 Key, action@60, sig@120)** —
  verified against the source `MGGP` table; the design's table and `GossipHeader` struct
  agree with it.
- **No name collision.** No existing `game_token`/`mesh_wire`/`checkpoint_core`/
  `receipt_verifier` module or test file exists (verified), so the new `addModule`
  registrations will not hit a duplicate-name error.

## Unverified / Wrong Assumptions

- **"When both accept they produce identical resulting records" (Property 3) is only
  partially covered by the described P3 test** — see Finding 2. The design's test observes
  the accept/reject bit but not resulting-record equality; this is a real gap against the
  source property, not just wording.
- **`classify` local view length** — the design does not state the local `ResourceViews`
  are re-sliced to the source lengths (Finding 1). Taken literally ("builds a local
  `ResourceViews` over those copies"), a full-capacity slice would diverge from `apply`'s
  bounds checks. Treated as a gap to fix, not a confirmed-correct claim.
- **`mesh_wire` decode check ordering** — asserted behavior ("magic mismatch → NonCanonical")
  is stated without a fixed precedence relative to the version check (Finding 3); the
  ordering is unverifiable from the design alone and must be pinned.
- **`consume` single-use vs idempotent** — the design calls `consume` a "pure guard"
  (idempotent) but the requirements/A3 only asked for an `Unbound` trigger; whether
  repeated `consume` should succeed is a design decision not confirmed against any
  requirement (Finding 6).
- **`GossipHeader.kind` round-trip equality** — the claim that header fields round-trip is
  not true for `kind` when `h.kind != action[1]` (Finding 4); the generic "all fields equal"
  assertion is wrong as stated.
- **Source `MGGP` signature coverage (`[0..120)` vs `[0..160)`)** — the source document is
  internally inconsistent (Finding 9). No ZPM-module impact, but the design inherits the
  ambiguity without flagging it.
