# SPDX-License-Identifier: Apache-2.0
alias Elzoo.HumanCommitment

{:ok, invited, [:publish_card]} =
  HumanCommitment.step(HumanCommitment.initial(), :open_invite, %{
    rev_matches: true,
    actor_is_steward_or_scribe: true
  })

{:ok, %{phase: :claimed, material_rev: 1, card_rev: 2}, [:publish_card]} =
  HumanCommitment.step(invited, :claim_steward, %{
    rev_matches: true,
    confirm_mode: {:direct_confirm, true, false},
    distinct_from_backup: true
  })
