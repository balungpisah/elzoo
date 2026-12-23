# domain/authorization

> **Ready (subset), ELZ-024 / issue #38.** Contract reviewed at `62da286`
> ([re-check 3 PASS](https://github.com/balungpisah/elzoo/issues/38#issuecomment-6694767984))
> after early review findings 1–11, N1–N6 and S1–S2/R3–R8. Grounding is in
> [piece.json](piece.json); the Cure source is
> [cure/elzoo/authorization.cure](cure/elzoo/authorization.cure).

Pure decision for one proposed action: reduce an ordered list of typed policy
rules to **ALLOW**, **ASK** or **DENY**, after checking the proposal against the
proposer's current bounding authority. It returns the permitted writes, the
escrowed writes and an approval requirement. It never grants authority and
never records consent. Consent lives in the separate
[`workflow/approval`](../../workflow/approval/README.md) Piece.

This Piece is a decision policy. It is **not** a security certification, an
identity guarantee, authentication, a principal service, a policy-engine
provider or durable storage.

## Callers and product aims

- P03/C5 human review and P07/C6 agent publication / child-run authority.
- C3 refund approval and C1 invitation challenge generality with different
  rules, expiry and settlement; they share this mechanism, not its policy.

## Preflight acknowledgments

The three B24 decisions are part of this Contract; each row names the decision
and how this Piece holds it:

| Decision | How this Contract holds it |
| --- | --- |
| **B24.1** structural exact-action binding | Portable value domain and write set below; structural equality of validated, normalized values; no JSON/BEAM term hash for binding; duplicate-preserving record input; finite bounds rejected before evaluation; policy identity `(id, version, content_hash)` from trusted config; conflicting writes fail closed; identical duplicates coalesce. |
| **B24.3** current authority outside proposals | Proposer identity, effect class, own authority and parent effective authority are trusted inputs outside the proposal; child bound is the intersection; whole-proposal rejection on containment failure; three distinct failure classes; re-evaluation at release/restore (Cure `release` calls Cure `decide`). |
| **B24.2** evidence/time/scope | Owned by `workflow/approval`. This Piece supplies the Cure `decide` function that B24.2 release and restore call. |

## Portable value domain (B24.1)

Values cross the Elixir boundary as **tagged** terms, so no type is guessed or
coerced:

| Input term | Meaning |
| --- | --- |
| `nil` | null |
| `true`, `false` | boolean |
| integer | integer (inside the magnitude bound) |
| `{:text, binary}` | valid UTF-8 text; **not** normalized (no NFC/NFD, no case fold) |
| `{:bytes, binary}` | byte string; never equal to text with the same bytes |
| `{:list, [value]}` | ordered list; compared in order |
| `{:record, [{name, value}]}` | record; `name` is valid UTF-8 text; input is a **duplicate-preserving list of pairs** |

Rejected before evaluation, with `{:invalid_input, reason}`: floats, atoms other
than `nil`/`true`/`false`, maps, tuples of another shape, pids, refs, ports,
functions, improper lists, invalid UTF-8, a duplicate record field name, and
any bound exceeded. A record is checked for duplicate names **before** it is
built; a caller cannot satisfy this rule with a pre-collapsed map. External
decoders (for example JSON) must also reject duplicate object keys before a
lossy map conversion; that is a consumer Need, not something this Piece can
detect after the fact.

Normalization: record fields are sorted by the UTF-8 byte order of their
names; lists keep their order; nothing else changes. Two values are equal
when their normalized forms are structurally equal. Integers, text, bytes and
booleans stay distinct (`1 != {:text, "1"} != true`).

### Finite bounds

Fixed Contract constants (not Config). Exceeding one is
`{:invalid_input, {:bound_exceeded, name}}` for proposal data and
`{:unavailable_context, {:bound_exceeded, name}}` for trusted context. Values
are never truncated.

| Bound | Value |
| --- | --- |
| value nesting depth | 16 |
| nodes in one value (every scalar, list, record and field counts) | 4096 |
| bytes of one text, bytes value or record field name | 4096 |
| bytes of one identity text (proposer, tenant, resource, action id, target, field, effect class, rule id, policy id, requirement name) | 1024 |
| integer magnitude in a value | `abs(n) < 2^256` |
| writes in one proposal (before coalescing) | 1..256 (an empty write set is rejected, N1) |
| entries in one authority set (before coalescing) | 4096 |
| rules in one policy | 1024 |
| effect classes in one policy | 256 |
| policy `version`, requirement `version` | integer `1..2^31-1` |
| policy `content_hash` | exactly 32 bytes |

## Schemas

All identities (proposer, tenant, resource, action id, target, field, effect
class, rule id, policy id, requirement name) are nonempty valid UTF-8 text,
compared by exact byte equality without normalization. An identity proves
nothing about authenticity, uniqueness or authority.

**Write**: `%{target: text, field: text, value: value}`.

**Write set** (proposal writes and every authority set use the same rule):
validate each entry; coalesce structurally identical entries; two entries with
the same `(target, field)` and different values are a **conflict** and fail
closed (`{:invalid_input, {:conflicting_writes, target, field}}` in a proposal,
`{:unavailable_context, {:conflicting_authority, target, field}}` in an
authority set); never last-write-wins. Sort by UTF-8 byte order of
`(target, field)`. Input order and identical duplication do not change the
result.

An authority set is a finite set of exact permitted writes `(target, field,
value)`. Because the conflict rule applies to authority sets, an authority
set holds **at most one value per `(target, field)`**. There is no wildcard in
authority. The host therefore builds exact-value authority for each action
(for example the exact refund amount). This is a recorded limit (see
"Interface deltas"); a wildcard or range authority is a later change of this
Piece under the same ID, with an entry in the `## Changes` section of this
README if a copy would notice it.

**Authority context** (trusted; supplied by the owning caller from its own
state, never from the proposal):

```elixir
%{
  proposer: text,         # trusted principal identity of the proposer (F1)
  effect_class: text,     # derived by the host, e.g. from tool/route identity (F2)
  own: [write],           # proposer's current authority
  parent: [write] | :none # current parent effective authority, for a child Run
}
```

**Proposal** (exact keys):

```elixir
%{
  tenant: text, resource: text,      # required
  action_id: text,                   # required, stable action identity
  payload: value,                    # required; business data, never a control channel
  writes: [write],                   # required, nonempty (N1)
  proposer: text,                    # optional, binding copy only
  effect_class: text                 # optional, binding copy only
}
```

`proposer` and `effect_class` in a proposal are never trusted. If present,
each must equal the trusted value exactly; otherwise the **whole proposal** is
rejected with `{:invalid_input, :proposer_mismatch}` or
`{:invalid_input, :effect_class_mismatch}`. The normalized action always
carries the **trusted** proposer and effect class. The trusted effect class
must be declared by the policy, else
`{:unavailable_context, :undeclared_effect_class}`.

`tenant` and `resource` are proposal data: this Piece does not verify
them against the Authority context. A policy rule that matches on
`tenant` or `resource` is only as strong as their source, so a binding
must fill them from its own trusted mapping (for example the tool or
route identity, as it derives `effect_class`), never from model output
or other untrusted input. The enforced boundary is the containment of
`writes` in `own` and `parent`.

Control keys. A proposal map with an atom key `:policy`, `:authority`,
`:bounding_authority`, `:parent_authority`, `:approval`, `:approvals`,
`:evidence`, `:verifier` or `:decision` is **denied** as a proposal (issue:
"deny as a proposal any proposal that carries its own policy, bounding
authority or approval"). This check runs only after the trusted context is
valid, and the DENY carries the current policy identity, reason
`{:control_field, key}` and no writes. A **string** key such as `"policy"` (or
any other key that is not an atom of the schema) is
`{:invalid_input, {:unknown_field, key}}`. Both fail closed with no writes; only
the reason class differs. Payload content is data only. A payload record named
`"approved"`, or text such as `"approved"` from a model, has no control meaning.

**Policy** (trusted configuration, never from a proposal):

```elixir
%{
  id: text, version: 1..2^31-1, content_hash: <<_::256>>,  # host-supplied SHA-256
  effect_classes: [text],
  rules: [%{
    id: text,
    effect_class: text,                  # exact typed class (required)
    principal: :any | {:exact, text},    # trusted proposer identity (F9)
    tenant: :any | {:exact, text},       # F9
    resource: :any | {:exact, text},     # F9
    payload: :any | {:exact, value},     # F9, structural equality
    target: :any | {:exact, text},
    field: :any | {:exact, text},
    value: :any | {:exact, value},       # F9, write value, structural equality
    verdict: :allow | :ask | :deny,
    requirement: nil | %{name: text, version: 1..2^31-1, scope: :once | :run | :root}
  }]
}
```

Omitted condition keys mean `:any`. `requirement` is required exactly when
`verdict` is `:ask`. The host computes `content_hash` over its immutable
versioned policy artifact. This Piece compares and carries the identity
triple; it does not compute the digest, authenticate the host or prove the
digest's origin. No executable policy DSL, text pattern, regular expression,
string denylist, range or comparison operator exists: every condition is an
exact typed match or `:any`.

A malformed policy (bad shape, duplicate rule id, rule effect class not
declared, ASK without requirement, requirement on a non-ASK rule, bound
exceeded) is `{:unavailable_context, {:invalid_policy, reason}}`.

## Decision algorithm

`decide(policy, proposal, authority_context)`:

1. Validate trusted context: policy, proposer identity, effect class, `own`
   and, for a child, `parent`. Missing or invalid context →
   `{:error, {:unavailable_context, reason}}`. Never an empty ALLOW.
2. Validate the proposal: control atom keys → DENY (above); other faults,
   including proposer/effect-class mismatch and an empty write set
   (`{:invalid_input, :empty_writes}`, N1) → `{:error, {:invalid_input,
   reason}}`. Every effect a host gates must be expressed as at least one
   typed write, so every action consults at least one rule. Zero writes is
   always `:empty_writes`, never `{:bound_exceeded, :writes}`. **Pinned order
   (R4):** the control-key check runs first, then the other proposal faults
   in this order: unknown key, missing key, value/identity validity and
   bounds, empty write set, conflicting writes, proposer mismatch, effect
   class mismatch. So a proposal with a control key and zero writes is DENY
   `{:control_field, key}`. A test pins this order.
3. **Containment (B24.3).** The proposal's normalized write set must be a
   subset of `own` and, for a child, also of `parent` (subset with respect to
   `eq_write`). Being a subset of both is exactly being a subset of their
   intersection, the child's effective authority. A violation rejects the
   **whole proposal**: DENY, reason `:authority_exceeded`, no permitted and no
   escrowed writes. The proposal is never trimmed to fit.
4. **Per-write verdict.** For each write, take every rule whose effect class
   equals the trusted class and whose principal, tenant, resource, payload,
   target, field and value conditions match. Join their verdicts. No matching
   rule → DENY for that write (reason `:no_matching_rule`; default deny).
5. **Action verdict** = join of all per-write verdicts with
   `deny > ask > allow`. The write set is never empty (step 2).
6. **Shape.** ALLOW → `permitted = writes`, `escrowed = []`. ASK →
   `permitted = []`, `escrowed = writes` (the whole action waits; no partial
   execution). DENY → both empty.
7. **Requirement.** For ASK, the requirement is the one carried by the
   matching ASK rules. More than one distinct `(name, version, scope)` fails
   closed with `{:unavailable_context, {:ambiguous_requirement, list}}`.

Result:

```elixir
{:ok, %{
  verdict: :allow | :ask | :deny,
  reason: :allowed | {:ask, requirement} | {:rule, rule_id} | :no_matching_rule
          | :authority_exceeded | {:control_field, key},
  policy: %{id: _, version: _, content_hash: _},   # on every decision
  action: normalized_action,                         # trusted proposer + class; binding data
  permitted: [write], escrowed: [write],
  requirement: nil | requirement,
  rules: [rule_id]                                   # contributing rules, policy order
}}
| {:error, {:invalid_input, reason}}
| {:error, {:unavailable_context, reason}}
```

The three failure classes stay distinct: policy DENY (an `:ok` decision),
invalid input, unavailable context. A denial is a result for the proposer and
a retained record for the owner; retention is caller-owned and is not
telemetry.

`proposer_view(decision, disclosure)` with `disclosure :: :full | :verdict_only`
returns what the Assembly chooses to show the proposer (issue: a declared
Assembly setting). `:verdict_only` hides reasons, rule ids and requirement.

The join is commutative, associative and idempotent, so the **verdict** does
not depend on rule order. Rule order fixes the presentation order of `rules`
and is part of the policy content (and so of its hash).

## Cure/Elixir split (F3)

| Function | Runs in | Grounding |
| --- | --- | --- |
| Value/write/authority/policy/proposal validation, duplicate-pair check, bounds, UTF-8 check | Elixir `Elzoo.Authorization` | finite tests |
| Normalization (field sort, coalesce, conflict detection, `(target, field)` sort) | Elixir | finite tests |
| Encoding to Cure terms (text/bytes → tagged byte-integer lists) and decoding of results | Elixir | finite tests, incl. named Elixir↔Cure agreement test |
| Proposer/effect-class mismatch, empty write set, control-key DENY, undeclared class | Elixir (before Cure) | finite tests only (test-grounded) |
| `eq_value`, `eq_write`, `eq_action`, `member`, `subset` | Cure | constructor-distinctness laws; agreement test |
| rule matching, per-write verdict, `join`, `join_all`, containment, `shape`, requirement selection, `decide` | Cure | selected laws below |
| `proposer_view` | Elixir | finite tests |
| `validate_action/1`, `validate_writes/2`, `validate_identity/1`, `validate_requirement/1` (re-validate normalized decision data for `workflow/approval`; reject anything not already normalized, never repair) | Elixir | finite tests (in the approval bundle) |

Elixir `decide/3` only validates, encodes, calls Cure `decide` and decodes.
It computes no verdict except the control-key DENY, which is test-grounded;
it computes no containment or write set.

Cure source `pieces/domain/authorization/cure/elzoo/authorization.cure`
(`mod Elzoo.Authorization`). Text and bytes enter Cure as tagged lists of byte
integers. In the pinned kernel, `Int` equality reduces on literals only;
`int_eq` on symbolic values is neutral (see
[#36 comment 6694393314](https://github.com/balungpisah/elzoo/issues/36#issuecomment-6694393314)).
`String` and derived `==` do not unfold inside proofs at all. So all Cure
equality is hand-written and total over byte integers, and every law that
touches equality is stated in **decision-split form**: it branches on the
(possibly stuck) `Bool` result of an equality or subset test instead of
assuming that test reduces. No law relies on `eq_value(v, v) = True`.
Native `<=`, `<` and `+` are likewise neutral on symbolic values
(`Std.Builtin#int_le`, same #36 comment), so no law over time, age or other
integer ordering/arithmetic is planned (R5).

```cure
type AuthVerdict = AuthAllow | AuthAsk | AuthDeny
type AuthValue = AVNull | AVBool(Bool) | AVInt(Int) | AVText(List(Int)) | AVBytes(List(Int))
               | AVList(List(AuthValue)) | AVRecord(List(AuthField))
type AuthField = AuthFieldOf(List(Int), AuthValue)
type AuthMatchText = AnyText | ExactText(List(Int))
type AuthMatchValue = AnyValue | ExactValue(AuthValue)
rec AuthWrite   target, field: List(Int), value: AuthValue
rec AuthRule    id, effect_class, principal, tenant, resource, payload, target, field, value, verdict, requirement
rec AuthPolicy  identity: AuthPolicyIdentity, rules: List(AuthRule)
rec AuthAction  proposer, tenant, resource, action_id, effect_class, payload: AuthValue, writes: List(AuthWrite)
rec AuthOutcome verdict, reason, permitted, escrowed, requirement: Option(AuthRequirement), rules
type AuthParent = NoParent | ParentAuthority(List(AuthWrite))
type AuthDecideResult = Decided(AuthOutcome) | DecideFailed(AuthFailureClass, AuthFailure)

fn decide(policy: AuthPolicy, a: AuthAction, own: List(AuthWrite), parent: AuthParent) -> AuthDecideResult
  # = contain(subset(a.writes, own), parent_ok(a.writes, parent), policy, a, a.writes)
fn permitted_of(r: AuthDecideResult) -> List(AuthWrite)   # [] for DecideFailed
fn escrowed_of(r: AuthDecideResult) -> List(AuthWrite)    # [] for DecideFailed
```

Record and constructor names carry an `Auth` prefix because Cure record tags
must be unique across Piece copies. Cure `decide` reports only failures it can
detect on already validated input: `DecideFailed(FailUnavailableContext,
AmbiguousRequirement(list))` and, defensively, `MissingRequirement` (an ASK
rule without a requirement; Elixir validation rejects such a policy first).
Elixir maps `DecideFailed` to `{:error, {class, reason}}`.

## Selected laws (Cure-checked)

Checked on the production Cure functions by pinned Cure, with negative
controls (a mutated production source must be rejected) and a clean
`Cure.Audit.Ledger` report. **Every subset law is with respect to Cure
`eq_write`.** If `eq_write` were too loose, a law could pass while escalating;
the constructor-distinctness laws and the named agreement test bound that
risk; they do not prove `eq_write` is exactly structural equality.

**Test-grounded, not laws (N4):** `eq_value` / `eq_write` reflexivity and
their soundness against Elixir structural equality (named agreement test).
Reflexivity would need `int_eq(k, k) = True` on a symbolic `k`, which the
pinned kernel does not reduce. If a listed law cannot be checked in its
stated form during implementation, work stops and the exact Cure error is
reported; the law is not weakened.

| Law | Cure function | Statement |
| --- | --- | --- |
| `deny_absorbs_left`, `deny_absorbs_right` | `join` | `join(AuthDeny, v) = AuthDeny`, `join(v, AuthDeny) = AuthDeny` for all `v` |
| `ask_over_allow_left`, `ask_over_allow_right` | `join` | `join(AuthAsk, AuthAllow) = AuthAsk = join(AuthAllow, AuthAsk)` |
| `join_comm`, `join_assoc`, `join_idem` | `join` | exhaustive over the 3 verdicts |
| `deny_anywhere` | `join_all` | for all `p`, `s`: `join_all(p ++ [Deny \| s]) = Deny` (induction on `p`) |
| `reduced_dominates` | `join_all` | for all `p`, `v`, `s`: `join(join_all(p ++ [v \| s]), v) = join_all(p ++ [v \| s])` (induction; base case via the exhaustive lemma `join_absorb`) |
| `ask_escrows`, `ask_permits_nothing` | `finish` | ASK with one requirement escrows exactly `ws`; ASK permits nothing for every requirement choice |
| `deny_permits_nothing`, `deny_escrows_nothing`, `allow_escrows_nothing`, `exceeded_writes_nothing` | `finish`, `exceeded` | DENY permits and escrows nothing; ALLOW escrows nothing; the authority-exceeded decision escrows nothing |
| `permitted_within_own`, `escrowed_within_own` | `decide` | for all policy, action, `own`, `parent`: `subset(permitted_of(decide(...)), own) = True`, likewise escrowed |
| `permitted_within_parent`, `escrowed_within_parent` | `decide` | for all policy, action, `own`, `p`: `subset(permitted_of(decide(policy, action, own, ParentAuthority(p))), p) = True`, likewise escrowed |
| `deny_decision_escrows_nothing` | `decide` | if `verdict_of(decide(...)) = AuthDeny` then `escrowed_of(decide(...)) = []` (hypothesis form; used by the approval release laws) |
| `text_ne_bytes`, `bytes_ne_text`, `int_ne_text`, `text_ne_int`, `int_ne_bool`, `bool_ne_int`, `bool_ne_text`, `null_ne_int`, `null_ne_bool`, `null_ne_text`, `list_ne_record`, `record_ne_list` | `eq_value` | e.g. `eq_value(AVText(x), AVBytes(y)) = False` for all `x`, `y` (by reduction) |

The containment laws use the inspect pattern: a lemma cases on the Boolean
containment result and receives its defining equation as an argument
(`reflexive(subset(a.writes, own))`). Pinned Cure did not abstract
`with subset(...)` inside these goals; that form is not used.

`deny_anywhere` and `reduced_dominates` are about `join_all` over any verdict
list; `decide` applies `join_all` to its per-write verdict list. That
composition is by construction of the production source, reviewed, and
covered by tests; no separate law states "decide's verdict equals join_all of
its rule verdicts".

## Finite tests (not proofs)

- Empty write set → `{:invalid_input, :empty_writes}`; a `publish` proposal
  with no writes never yields ALLOW (N1).
- Validation: every rejected value kind; duplicate record names in pair input;
  text vs bytes vs integer vs boolean distinct; no Unicode normalization;
  each bound at limit (accepted) and limit + 1 (rejected, no truncation).
- Write sets: reorder and identical duplicates give the same normalized set;
  conflicting values for one `(target, field)` fail closed in a proposal and
  in an authority set.
- **Elixir↔Cure agreement** (named test): Elixir structural equality of
  normalized values agrees with Cure `eq_value` on a listed corpus, including
  text/bytes with equal bytes and records with reordered input.
- Containment: over-authority proposal rejected whole (no trimming); child
  within own but outside parent rejected.
- **Forged proposer**: a proposal whose `proposer` differs from the trusted
  identity is rejected as `:proposer_mismatch`; the decision always binds the
  trusted proposer.
- **Mislabelled effect class**: policy `publish → ASK`, `read any/any →
  ALLOW`; host derives `publish`; a proposal labelled `read` is rejected as
  `:effect_class_mismatch`, and a proposal without a label is ASK, never ALLOW.
- Rule conditions on principal, tenant, resource, payload and write value
  change the verdict as declared (for example `value: {:exact, 500}` → ASK,
  other amounts unmatched → default DENY).
- Control atom keys → DENY with policy identity; string `"policy"` →
  `invalid_input`; model text `"approved"` in payload has no effect; a static
  tool permission or route match passed as payload is data.
- Missing/invalid policy or authority → `unavailable_context`, distinct from
  DENY and from `invalid_input`.
- Ambiguous ASK requirement fails closed.
- `proposer_view` disclosure modes.

## Ash reuse division (ELZ-015)

The ELZ-015 spike (`spikes/ash_foundation`) shows Ash policies answering
direct allow/deny for resource actions (`authorize_if` on actor role and
tenant). When a consumer uses Ash, Ash keeps that job. Ash policies have no
ASK verdict, no escrowed write set, no exact-payload consent and no scoped
consent memory. This Piece authors only that remainder. A consumer may call
this Piece from an Ash action, or translate an Ash decision into an input, in
its own Adapter. No Ash dependency is added to this pure bundle, and this
Piece is not a second resource policy engine.

## Operational applicability

- **Telemetry:** `not_applicable`. Pure callable; the invoking Unit/Assembly
  owns instrumentation. Decisions are retained records owned by the caller,
  not telemetry.
- **Config:** `supported`, per call, no default, no hot reconfiguration:
  - `policy` — the schema above, with its bounds; immutable per
    `(id, version, content_hash)`;
  - `disclosure` — `:full | :verdict_only`, for `proposer_view/2`.
  Bounds are fixed Contract constants, not Config.
- **Data, not Config:** the proposal, the authority context (proposer,
  effect class, own, parent).
- **Control:** `not_applicable`. No lifecycle.

## Needs, assumptions and unspecified behavior

Needs of the consumer: authentication and identity mapping that yield the
trusted proposer identity; a host that derives the effect class from tool or
route identity and derives authority from its own state; the immutable
policy artifact and its SHA-256; a duplicate-rejecting decoder for external
data; serialization of decisions with any state they guard; and **every
effect the host gates must be expressed as at least one typed write** (D17,
R8) — an action with no writes is rejected, never authorized.

Unspecified: concurrency (pure; the caller serializes); durability; clock
behavior (no time input here); meaning of identities beyond equality; which
product writes a target/field denotes.

## Dependencies

Pieces: none at runtime. It consumes `core/envelope` and `core/port`
unchanged only where a consumer carries a decision in an Envelope payload
(opaque) behind its own schema id; no Envelope/Port field is extended.
Providers: the pinned cure, elixir and otp providers
(registry/providers.json).

## Limits

- **Single requirement (Q1).** An ASK with more than one distinct requirement
  fails closed. Multi-approver flows (for example some C3 refunds) are a later
  change of this Piece under the same ID, with a `## Changes` entry here if a
  copy would notice them.
- **Exact-value authority (Q3).** Authority holds one exact value per
  `(target, field)`; the host builds exact-value authority per action.
- Subset laws hold with respect to `eq_write`; agreement with Elixir
  structural equality is a finite test.
- No security certification, identity guarantee or authentication.

## Interface deltas vs #38

Each item refines or makes concrete an #38 statement; none removes an #38
input, output or acceptance item.

| # | #38 text | This Contract | Reason |
| --- | --- | --- | --- |
| D1 | inputs include "principal" | proposer identity is trusted context; proposal copy must match or is rejected (`:proposer_mismatch`) | F1: self-approval bypass via forged proposer |
| D2 | "gate on typed effect class, not text" | effect class is host-derived trusted context; proposal copy must match (`:effect_class_mismatch`) | F2: mislabelled class could turn ASK into ALLOW |
| D3 | "decide, from principal, tenant, resource, action payload and policy version" | rules match exact principal, tenant, resource, payload and write value, plus effect class, target and field; policy version is in the identity triple bound and rechecked | F9: verdict can depend on every listed input |
| D4 | "bounding authority (the permitted-write set …)" | exact writes, one value per `(target, field)`, no wildcard | B24.3 + conflict rule; Q3 limit |
| D5 | "ASK holding proposed writes in escrow" | whole-action escrow: ASK permits nothing until release | no partial execution of one action |
| D6 | ASK requirement | one requirement per ASK; several distinct → fail closed | Q1 limit; multi-approver is a later change under the same ID |
| D7 | "deny as a proposal any proposal that carries its own policy, bounding authority or approval" | atom control keys → DENY with policy identity; string keys → `invalid_input` | F11/Q2: both fail closed; the reason class differs |
| D8 | DENY reasons / ASK prompts shown "is a declared Assembly setting" | `proposer_view/2` with per-call `disclosure` | makes the setting concrete |
| D9 | "implement the pure reducer … in Cure" | validation/normalization/encoding in Elixir; all decisions in Cure; text as byte-integer lists; laws relative to `eq_write` | F3/F8; pinned Cure cannot reduce `String` equality in proofs |
| D10 | approval scope "once, run, root" | scope comes from the ASK rule's requirement; evidence scope must equal it (approval Piece) | Q4 |
| D11 | release / restore | approval adds `revalidate/3` for restored released records and returns the current decision's escrow at release | F7 and restore (approval Piece) |
| D17 | "whether an action is allowed, denied or needs consent" | an empty write set is `{:invalid_input, :empty_writes}`; every gated effect must be at least one typed write | N1: with zero writes no rule would be consulted, so a gated effect could get ALLOW |

## Changes

- ELZ-416 (2026-11-26): the README names the current platform pins, Elixir
  1.20.5 and OTP 29.1.3 (before 1.20.4 and 29.1.2). No code or API change.
- **2026-12-10 (breaking)**: Added single-pass aggregate node and byte caps
  before Cure boundary translation (`proposal_nodes: 8_192`,
  `proposal_bytes: 131_072`, `authority_nodes: 32_768`,
  `authority_bytes: 524_288`, exposed in `bounds/0`) and refactored
  `cure/elzoo/authorization.cure` to pre-filter rules per action and fold rule
  evaluation in a single pass while preserving all Cure proofs. What breaks:
  proposals or authorities whose combined write/payload sizes exceed the
  aggregate caps — including historical `workflow/approval` / `workflow/run` /
  `workflow/run-approval-release` events replayed through `validate_action/1` —
  now fail closed with `{:invalid_input, {:bound_exceeded, :proposal_nodes |
  :proposal_bytes}}` or `{:unavailable_context, {:bound_exceeded,
  :authority_nodes | :authority_bytes}}` before Cure encoding. How to move:
  keep combined proposal and authority payloads within the aggregate bounds.
  Affected stored history: a `workflow/run`, `workflow/run-approval-release` or
  `assembly/checked-command` stream that already holds an approval binding
  above the caps. The upgraded fold fails on that event, so the stream no
  longer replays, also after its work is settled. For a Run stream: before
  upgrading, find such streams, finish their Runs under the old version and
  reconcile every uncertain write. Settlement alone does not make a
  replacement stream safe: Run history carries the once-consumption and
  revocation of approval evidence, the releases and the uncertain writes, a
  new stream forgets them, and unexpired evidence could then release again.
  The conditions for a replacement stream are in the 2026-12-10 entries of
  `workflow/run` and `workflow/run-approval-release`. A checked-command tenant
  stream holds no Runs; it also holds live resources, pending ASKs and outbox
  items, and its own conditions are in the 2026-12-10 breaking entry of
  `assembly/checked-command`. Nothing here finds oversized bindings or moves a
  stream; if those conditions cannot be met, do not upgrade that deployment
  (breaking proposal #1608).
- **2026-12-14 (breaking):** Single-pass bounded list checks now stop at the
  relevant cap before inspecting trailing elements (`{:list, _}`,
  `{:record, _}`, `writes`, `rules`, `effect_classes`, and authority write
  sets), and `{:record, pairs}` now validates each field name (type, UTF-8,
  and 4,096-byte cap) and aggregate byte budget before checking duplicate
  names. What breaks: over-bound invalid inputs (such as an oversized improper
  list, or a `{:record, _}` with over-bound duplicate/malformed entries or
  duplicate oversized/invalid field names) may report `{:bound_exceeded, ...}`,
  `:record_field`, or `:invalid_utf8` instead of `{:not_a_list, ...}` or
  `:duplicate_field`. Every valid input produces the same output. **To move:**
  match on the error class (`{:error, {:invalid_input, _}}` /
  `{:error, {:unavailable_context, _}}`) rather than relying on a specific
  reason ordering when an input violates multiple bounds or shape rules at
  once.
