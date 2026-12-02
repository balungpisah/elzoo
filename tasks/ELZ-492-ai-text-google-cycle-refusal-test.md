# ELZ-492 — integration/ai-text-google: G3 accepts either refusal of an in-place reference cycle

- Dependencies: ELZ-416

## Outcome and scope

Reporting issue: #1113 (ordering prerequisite of ELZ-472). Test-only repair of
one ready Piece. The implementation PR must include `Closes #<this task's
issue>`; it does not close #1113.

On `main`, the G3 test of `integration/ai-text-google`
(`pieces/integration/ai-text-google/test/elzoo/ai_text_google_test.exs`,
test "G3 shapes generateContent cannot express exactly are refused before any
request (admission)", line 347) lists `{%{"output_schema" => %{"$ref" =>
"#"}}, :unsupported_feature}` at line 393: today ai-text builds that schema
with JSV and the Google provider's own cycle check refuses it. ELZ-472 makes
`integration/ai-text` check request schemas with `core/payload-schema`'s
bounded untrusted checker, which refuses an in-place reference cycle, and
`Elzoo.AiText.Prepare` runs that check before the provider's
(`pieces/integration/ai-text/lib/elzoo/ai_text/prepare.ex` lines 56-59). After
ELZ-472 merges, this case is `invalid_request`, so the exact expectation would
turn `main` red. This task merges first and makes the test true before and
after ELZ-472 without weakening what it checks:

- Remove the `{"$ref":"#"}` entry from the `cases` list. After the `for`
  loop over `cases`, assert that `refused(request(%{"output_schema" =>
  %{"$ref" => "#"}}))` is `{:error, {:refused, reason}}` with `reason` in
  `[:unsupported_feature, :invalid_request]`. `refused/2` already asserts
  that no request reached the provider stub, so either answer is still a
  refusal before sending. A comment names #1113 and says which layer gives
  which reason.
- Add to `cases`
  `{%{"output_schema" => %{"type" => "object", "properties" => %{"x" => %{"$ref" => "#"}}}}, :unsupported_feature}`:
  a cycle through a property is not an in-place cycle, so ai-text accepts it
  both before and after ELZ-472, and the provider's own cycle check stays
  covered with its exact reason.
- No other test, no `lib/`, `cure/`, `examples/`, `README.md` or
  `piece.json` change, no index row (the `AGENTS.md` section 1 test-only
  repair conditions).

Shape chosen: this companion task first, with ELZ-472 depending on it, so
`main` is green after every merge. ELZ-472 cannot be shaped so the provider's
refusal is what this case sees without letting an in-place cycle through to
the provider, which is the defect of #1113.

Paths: `pieces/integration/ai-text-google/test/elzoo/ai_text_google_test.exs`.
New external dependencies: none.

## Acceptance

- On `main` (before ELZ-472) `mix test pieces/integration/ai-text-google/test`
  passes, and the `{"$ref":"#"}` check sees `:unsupported_feature`.
- With ELZ-472's `Elzoo.AiText.Schema` applied as a temporary local edit (not
  committed), the same test passes and the check sees `:invalid_request`;
  record both runs.
- The new property-cycle case is `:unsupported_feature` in both runs.
- Run `mix test pieces/integration/ai-text-google/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`; report commands
  and exit codes. Require a green exact-head hosted `check-piece`, the review
  of `AGENTS.md` section 6 (light: a test-only change), and the automated
  review pass (or authorized replacement) before the merge queue.
