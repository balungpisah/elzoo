# ELZ-620 — share the AI retry decision while preserving independent interfaces

- Dependencies: none

## Outcome and scope

R15 of the BotBrigade review found the same retry/deadline decision copied in
`integration/ai-text` and `integration/ai-embedding`. Add the neutral decision
to the existing ready Piece `delivery/retry-timeout`, then make both AI Pieces
delegate to it. Keep `Elzoo.AiText.Retry.next/4` and
`Elzoo.AiEmbedding.Retry.next/4` public APIs, return shapes, outcome vocabularies,
schema IDs and independently installable dependency closures unchanged.

The shared operation accepts a validated neutral `DeliveryResult` map and the
existing `now_ms` / `deadline_ms` options. It must classify and decide through
the existing `Elzoo.RetryTimeout` policy, retry only the attested neutral
`timed_out` / `not_dispatched` / `unavailable` result, stop at deadline equality
(`now_ms + delay >= deadline_ms`), and preserve `:settle`, `:permanent`,
`:exhausted`, `:unresolved`, `:deadline` and invalid-result errors. The two AI
wrappers retain their family-specific mapping from provider tags to neutral
envelopes and keep text-only `input_unavailable` as text's attested no-send
outcome; embedding continues to attest only `credentials_unavailable`.

This is an in-place change to `delivery/retry-timeout`; no new Piece ID or
dependency is introduced. The ready Piece Contract, README and manifest
grounding name the shared operation. The AI READMEs explain that their public
wrappers delegate to the neutral operation. The consumer refresh is a separate
coordinated take from the merged, green upstream revision; no consumer receipt
is edited by hand and no CI pin points at an unpublished commit.

## Owned paths

- `pieces/delivery/retry-timeout/**`
- `pieces/integration/ai-text/lib/elzoo/ai_text/retry.ex`
- `pieces/integration/ai-text/README.md`
- `pieces/integration/ai-text/test/elzoo/ai_text_test.exs`
- `pieces/integration/ai-embedding/lib/elzoo/ai_embedding/retry.ex`
- `pieces/integration/ai-embedding/README.md`
- `pieces/integration/ai-embedding/test/elzoo/ai_embedding_test.exs`
- the `delivery/retry-timeout`, `integration/ai-text` and
  `integration/ai-embedding` rows of `docs/plans/release-plan.json`, their
  manifest hashes/notes when required, and generated ledger/views/dependencies

No root application source, dependency pin, workflow, provider implementation,
or consumer receipt is edited in this upstream task.

## Acceptance

1. The new neutral operation is implemented in the existing
   `delivery/retry-timeout` source and documented in its README/manifest. It
   has no dependency on either AI Piece, and a fresh selection of
   `delivery/retry-timeout` compiles and runs its own tests.
2. Both AI wrappers call the shared operation after their existing
   family-specific envelope conversion. Their public `next/4` calls produce
   byte-for-byte equivalent decisions for completed, permanent, exhausted,
   unresolved, no-send retry and deadline cases.
3. The interface tests cover deadline equality, attested no-send outcomes,
   text-only `input_unavailable`, forbidden redispatch for dispatched/unknown
   outcomes and the `:redispatch_idempotent` policy's still-forbidden AI
   redispatch. Invalid neutral results remain rejected.
4. Independent installation is demonstrated by the selected Piece consumer
   checks for `delivery/retry-timeout`, `integration/ai-text` and
   `integration/ai-embedding`; neither AI selection requires the other.
5. Run the relevant Piece checks, Registry/ledger checks, the exact-head
   hosted check and the required independent review. Record listed scenarios
   and any negative controls in the pull request. Verify `git diff --check`.

## Negative controls

- Temporarily make the shared operation retry every `:retry` decision without
  checking the neutral no-send attestation; the AI tests for throttled,
  overloaded, timeout and transport/unknown outcomes must fail, then restore
  the implementation.
- Temporarily change the deadline guard from `>=` to `>`; the text and
  embedding deadline-equality assertions must fail, then restore it.
- Temporarily make one wrapper bypass the shared operation; the source audit or
  delegation assertion must fail, then restore it.

All temporary edits are reverted before any commit.

## Grounding and limits

The existing Cure retry-policy laws and delivery envelope contract remain the
grounding for classification and policy decisions. The new neutral operation
does not add a provider guarantee, idempotency proof, durability, telemetry or
automatic retry of possibly dispatched results. The finite AI interface tests
and copied-consumer checks are evidence of the named scenarios, not universal
proofs.
