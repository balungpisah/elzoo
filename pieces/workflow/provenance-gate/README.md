# workflow/provenance-gate

Use `Elzoo.ProvenanceGate` when a person confirms suggested fields or a
workflow needs to decide whether evidence can clear a rule. This pure
Operator accepts symbolic inputs and makes no identity or storage calls.

- `check_gate(kind, source)` returns `:allowed` for every `:advisory_flag`.
  A `:deterministic_rule` accepts `:human_entered`, `:computed_from_human`
  and `:system_recorded`. It refuses `:ai_inferred` and
  `:ai_extracted_human_confirmed` with `{:refused, :ai_clear_forbidden}`.
  Unknown inputs return `{:error, :invalid_gate_input}`.
- `confirm_mode_decision({:direct_confirm, verified, requires_witness})`
  checks the witness requirement first. Otherwise the actor must be verified.
  For `{:witnessed_confirm, authorized, distinct}` both facts must hold.
  Success returns `{:allowed, occupancy, :human_entered}` with `:direct_held`
  or `:witnessed_held`. Refusals name `:witness_required`, `:unverified_actor`
  or `:invalid_witness`. Malformed modes return `{:error, :invalid_confirm_mode}`.
- After assent, `resolve_slot_provenance/1` changes only `:ai_inferred` to
  `:ai_extracted_human_confirmed`. `resolve_slot_provenances/1` maps each
  slot independently. A manual Scribe edit remains `:human_entered`. A bad
  source fails the whole operation with `{:error, :invalid_provenance}`.
- `validate_epistemic/1` returns `:ok` for `:reported`, `:observed`, `:verified`,
  `:disputed` and `:corrected`, otherwise `{:error, :invalid_epistemic_state}`.

## Evidence and limits

The manifest names one Cure equality proof, for mandatory witnessing, and
two fixed cases recorded as type checks, for deterministic refusal (both AI
constructors) and a manual edit: every operand is a constant, so they are not
quantified laws. Fatal-warning type checking and a
trust-closure audit cover the pure Cure source. ExUnit exercises the public
translation, negative compile controls and the compiler-free BEAM interface.
There is no monitor. The upstream contracts are Cure reduction and
tag erasure, Elixir and OTP. The host must authenticate actors,
verify the witness is a distinct authorized Scribe and supply honest facts.
Human assent does not change the origin of an AI suggestion into a manual edit.
