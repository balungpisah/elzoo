# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.HumanCommitmentTest do
  use ExUnit.Case, async: true
  alias Elzoo.HumanCommitment, as: H

  defp advance(state, command, facts, card, effects) do
    assert {:ok, next, ^effects} = H.step(state, command, Map.put(facts, :rev_matches, true))
    assert {next.material_rev, next.card_rev} == {1, card}
    next
  end

  test "edition 1.1 to 1.7, witnessed promotion, event-night substitution and next-day completion" do
    Code.eval_file("../../examples/human_commitment.exs", __DIR__)
    direct = {:direct_confirm, true, false}
    backup = %{confirm_mode: direct, distinct_from_steward: true}

    late =
      H.initial()
      |> advance(:open_invite, %{actor_is_steward_or_scribe: true}, 1, [:publish_card])
      |> advance(:claim_steward, %{confirm_mode: direct, distinct_from_backup: true}, 2, [
        :publish_card
      ])
      |> advance(:claim_backup, backup, 3, [:publish_card])
      |> advance(:cutoff_tick, %{clock_at_or_past_cutoff: true}, 3, [])
      |> advance(:withdraw_steward, %{actor_can_withdraw_steward: true}, 4, [
        :publish_card,
        :alert_fallback
      ])

    assert late.fallback == :late_withdrawal

    assent = %{
      confirm_mode: {:witnessed_confirm, true, true},
      assenting_member_is_current_backup: true,
      offline_notice_actor_valid: true
    }

    for {key, reason} <- [
          assenting_member_is_current_backup: :not_current_backup,
          offline_notice_actor_valid: :missing_offline_notice
        ] do
      facts = Map.merge(assent, %{key => false, rev_matches: true})
      assert {:refused, ^reason, ^late} = H.step(late, :promote_backup_to_steward, facts)
    end

    promoted =
      advance(late, :promote_backup_to_steward, assent, 5, [:publish_card, :notify_offline_holders])

    assert promoted.steward == :witnessed_held and promoted.backup == :unoccupied

    active =
      promoted
      |> advance(:claim_backup, backup, 6, [:publish_card])
      |> advance(
        :report_steward_no_show,
        %{actor_is_steward_or_scribe: true, event_window_open: true},
        7,
        [:publish_card]
      )

    assert active.phase == :backup_active

    assert advance(active, :complete_handoff, %{clock_at_or_past_event_start: true}, 7, []).phase ==
             :completed
  end

  test "malformed inputs cannot silently authorize a transition" do
    assert {:error, :invalid_command} = H.step(H.initial(), :open_invite, %{rev_matches: true})

    assert {:error, :invalid_command} =
             H.step(H.initial(), :open_invite, %{rev_matches: true, actor_is_steward_or_scribe: 1})

    assert {:error, :invalid_state} =
             H.step(%{H.initial() | card_rev: -1}, :raise_dispute, %{rev_matches: true})
  end

  test "rejects backup_active state with occupied backup and scales down directly in Cure on active backup no-show" do
    for slot <- [:direct_held, :witnessed_held] do
      malformed = %{H.initial() | phase: :backup_active, steward: :direct_held, backup: slot}

      assert {:error, :invalid_state} =
               H.step(malformed, :report_active_backup_no_show, %{
                 rev_matches: true,
                 actor_is_steward_or_scribe: true,
                 event_window_open: true
               })

      assert {:error, :invalid_state} =
               H.step(malformed, :raise_dispute, %{rev_matches: true})
    end

    # Even if Cure is called directly with an unvalidated HcCore where phase == HcBackupActive
    # and backup != HcUnoccupied, HcReportActiveBackupNoShow scales down directly instead of
    # staying in HcBackupActive.
    unvalidated =
      {:HcState,
       {:HcCore, :HcBackupActive, false, :HcCutoffClaimed, :HcDirectHeld, :HcWitnessedHeld,
        :HcNoFallback}, 1, 1, false}

    assert {:HcAccepted,
            {:HcCore, :HcScaledDown, false, :HcCutoffClaimed, :HcUnoccupied, :HcWitnessedHeld,
             :HcEventNightUnfilled}, :HcFallbackAlert} =
             apply(:"Cure.Elzoo.HumanCommitment", :decide, [
               unvalidated,
               {:HcReportActiveBackupNoShow, true, true},
               true
             ])

    assert {:HcRefused, :HcUnauthorized} =
             apply(:"Cure.Elzoo.HumanCommitment", :decide, [
               unvalidated,
               {:HcReportActiveBackupNoShow, false, true},
               true
             ])

    assert {:HcRefused, :HcEventWindowClosed} =
             apply(:"Cure.Elzoo.HumanCommitment", :decide, [
               unvalidated,
               {:HcReportActiveBackupNoShow, true, false},
               true
             ])
  end

  @path Path.expand("../../cure/elzoo/human_commitment.cure", __DIR__)
  @source File.read!(@path)
  @roots Mix.Project.config() |> Keyword.get(:cure_paths, ["cure"]) |> Enum.map(&Path.expand/1)
  @opts [warnings_as_errors: true, source_roots: @roots]

  test "audit includes imported production confirmation decisions and all eight laws" do
    assert {:ok, env} = Cure.Compiler.check_source(@source, @opts)
    assert {:ok, expanded, paths} = Cure.Audit.TrustClosure.expand(env, @path, source_roots: @roots)
    assert inspect(paths) =~ "provenance_gate.cure"
    report = Cure.Audit.Ledger.audit_env(expanded)

    for key <- [:axioms, :holes, :unresolved, :unaudited, :opaque, :not_proven_total],
        do: assert(Map.fetch!(report, key) == [])

    assert report.absurd == 0

    assert length(
             Regex.scan(~r/@total true\s+@reducible\s+fn \w+\([^\n]* -> Equivalent\(/, @source)
           ) == 8
  end

  test "reject false publication law, mismatched result type and incomplete proof" do
    for {from, to, reason} <- [
          {"HcPublish() -> edition(m, c + 1", "HcPublish() -> edition(m, c", :conversion_failure},
          {"HcQuiet() -> edition(m, c, d, [])", "HcQuiet() -> HcDraft()", :branch_type},
          {"reflexive(HcRefused(HcMissingOfflineNotice()))", "?unfinished", :unfilled_hole}
        ] do
      assert String.contains?(@source, from)

      source =
        @source
        |> String.replace("mod Elzoo.HumanCommitment", "mod Elzoo.HcNegative")
        |> String.replace(from, to)

      assert {:error, {:codegen_error, failure}} = Cure.Compiler.compile_and_load(source, @opts)

      cause =
        case failure do
          {:source_context, inner, _} -> elem(inner, 0)
          other -> elem(other, 0)
        end

      assert cause == reason
    end
  end

  test "both compiled Pieces run without Cure.Compiler" do
    script = """
    :non_existing = :code.which(Cure.Compiler)
    alias #{inspect(H)}, as: H
    {:ok, s, [:publish_card]} = H.step(H.initial(), :open_invite, %{rev_matches: true, actor_is_steward_or_scribe: true})
    {:ok, %{steward: :witnessed_held, card_rev: 2}, [:publish_card]} = H.step(s, :claim_steward, %{rev_matches: true, confirm_mode: {:witnessed_confirm, true, true}, distinct_from_backup: true})
    """

    ebin = H |> :code.which() |> List.to_string() |> Path.dirname()

    assert {_, 0} =
             System.cmd("elixir", ["-pa", ebin, "-e", script],
               stderr_to_stdout: true,
               env: [{"ERL_LIBS", nil}]
             )
  end
end
