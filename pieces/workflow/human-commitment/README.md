# workflow/human-commitment

Use `Elzoo.HumanCommitment.initial/0` for a new handoff in `:draft` at edition
`{1, 0}`. Call `step(state, command, facts)` with a command atom and a map of
verified facts. The result is `{:ok, successor, effects}` or
`{:refused, reason, original}` with no effects. Invalid shapes yield
`{:error, :invalid_command}` or `{:error, :invalid_state}`. The caller owns
the state and supplies only initial or previously accepted states.

For well-formed inputs the precedence is terminal phase, stale revision,
invalid command phase, then command-specific guards. Include `rev_matches`
for every command. All facts below are booleans except `confirm_mode`,
which uses the direct or witnessed tuple from `workflow/provenance-gate`.
Omitting `offline_notice_actor_valid` means false.

| Command | Additional facts | Behavior |
| --- | --- | --- |
| `open_invite` | `actor_is_steward_or_scribe` | Draft to invited, first card |
| `record_delivery_quorum` | none | Invited or claimed, record once while pending |
| `claim_steward` | `confirm_mode`, `distinct_from_backup`, `offline_notice_actor_valid` | Invited or scaled down to claimed, require notice after cutoff |
| `claim_backup` | `confirm_mode`, `distinct_from_steward` | Fill vacant backup when invited, claimed or scaled down |
| `withdraw_steward` | `actor_can_withdraw_steward` | Reopen before cutoff, otherwise scale down. An active backup leaving triggers event-night fallback |
| `promote_backup_to_steward` | `confirm_mode`, `assenting_member_is_current_backup`, `offline_notice_actor_valid` | Recover from late withdrawal with fresh assent and notice, clearing backup |
| `withdraw_backup` | `actor_can_withdraw_backup` | Clear occupied backup when invited, claimed or scaled down |
| `cutoff_tick` | `clock_at_or_past_cutoff` | Keep claimed, scale down an unclaimed invitation with quorum, or alert once without quorum |
| `t24_finalize_tick` | `clock_at_or_past_t24` | Scale down an invited, previously alerted handoff |
| `material_shift` | `actor_is_maintainer_or_scribe`, `new_cutoff_passed` | Reset both holdings and delivery, reprompt or scale down if late |
| `report_steward_no_show` | `actor_is_steward_or_scribe`, `event_window_open` | Activate held backup or scale down |
| `report_active_backup_no_show` | same | Scale down the active backup |
| `raise_dispute` | none | Mark disputed and notify without blocking later decisions |
| `complete_handoff` | `clock_at_or_past_event_start` | Close claimed, active backup or scaled down, including next-day closeout |
| `cancel_handoff` | `actor_is_maintainer_or_scribe` | Cancel any nonterminal handoff |

The caller serializes by handoff, checks due timers before other commands,
verifies role identity and authorization, and supplies an actual notice
recipient when claiming post-cutoff. For witnessed promotion compare the
attested member to the current backup. The distinct Scribe is the witness.
No identity, free text, clock or persistence enters the Operator.

Apply the ordered symbolic effects after committing state. Only material
shifts increment `material_rev`. Only `:publish_card` increments `card_rev`.
Publish only when both revisions still match. A backup change publishes
only during `:claimed`. Dispute and quorum updates never publish.

## Evidence

The manifest scopes eight Cure equality laws to the decision functions they
check. Type checking includes totality and cross-Piece imports with fatal
warnings. Tests cover the transitive trust audit, compile negatives, a
compiler-free runtime and a witnessed edition trace. The breadth-first
oracle compares each reachable abstract state against the independently
written transition table. It checks both counter deltas before discarding
absolute counters, which never influence guards. Host truthfulness and
ordering remain assumptions. Upstream contracts are Cure, Elixir
and OTP. There is no runtime monitor.

## Changes

- **2026-12-15 (breaking):** `Elzoo.HumanCommitment.step/3` now rejects state
  maps where `phase == :backup_active` and `backup != :unoccupied` with
  `{:error, :invalid_state}`, and the Cure transition
  `HcReportActiveBackupNoShow` now scales down directly to `HcScaledDown`
  (`HcEventNightUnfilled`) instead of delegating to `absent/3`. All states
  reachable from `initial/0` already satisfy `phase == :backup_active =>
  backup == :unoccupied`. **To move:** supply only states produced by
  `initial/0` and accepted `step/3` transitions (or ensure `:backup_active`
  states have `backup: :unoccupied`).
