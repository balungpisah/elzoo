# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.HumanCommitmentOracleTest do
  use ExUnit.Case, async: true
  alias Elzoo.HumanCommitment, as: H

  # Independent transition table. Enumerate only the facts each command reads,
  # including all eight confirmation modes and stale copies of every input.
  @live [:invited, :claimed, :scaled_down, :backup_active]
  @roster [:invited, :claimed, :scaled_down]
  @bool [true, false]
  @modes for k <- [:direct_confirm, :witnessed_confirm], a <- @bool, b <- @bool, do: {k, a, b}
  @commands [
    {:open_invite, [:actor_is_steward_or_scribe], [:draft]},
    {:record_delivery_quorum, [], [:invited, :claimed]},
    {:claim_steward, [:confirm_mode, :distinct_from_backup, :offline_notice_actor_valid],
     [:invited, :scaled_down]},
    {:claim_backup, [:confirm_mode, :distinct_from_steward], @roster},
    {:withdraw_steward, [:actor_can_withdraw_steward], [:claimed, :backup_active]},
    {:promote_backup_to_steward,
     [:confirm_mode, :assenting_member_is_current_backup, :offline_notice_actor_valid],
     [:scaled_down]},
    {:withdraw_backup, [:actor_can_withdraw_backup], @roster},
    {:cutoff_tick, [:clock_at_or_past_cutoff], [:invited, :claimed]},
    {:t24_finalize_tick, [:clock_at_or_past_t24], [:invited]},
    {:material_shift, [:actor_is_maintainer_or_scribe, :new_cutoff_passed], @live},
    {:report_steward_no_show, [:actor_is_steward_or_scribe, :event_window_open], [:claimed]},
    {:report_active_backup_no_show, [:actor_is_steward_or_scribe, :event_window_open],
     [:backup_active]},
    {:raise_dispute, [], @live},
    {:complete_handoff, [:clock_at_or_past_event_start], [:claimed, :backup_active, :scaled_down]},
    {:cancel_handoff, [:actor_is_maintainer_or_scribe], [:draft | @live]}
  ]

  defp variants([]), do: [%{}]

  defp variants([k | rest]) do
    values = if k == :confirm_mode, do: @modes, else: @bool
    for f <- variants(rest), v <- values, do: Map.put(f, k, v)
  end

  test "breadth-first closure of all reachable symbolic states and command outcomes" do
    inputs =
      for {cmd, keys, phases} <- @commands,
          f <- variants([:rev_matches | keys]),
          do: {cmd, phases, f}

    first = H.initial()

    assert first == %{
             phase: :draft,
             material_rev: 1,
             card_rev: 0,
             disputed: false,
             sufficient_delivery: false,
             fallback: :no_fallback,
             cutoff_decision: :cutoff_pending,
             steward: :unoccupied,
             backup: :unoccupied
           }

    visited = bfs(:queue.from_list([first]), MapSet.new([abstract(first)]), inputs)
    assert MapSet.new(visited, & &1.phase) == MapSet.new([:draft, :completed, :cancelled | @live])
    assert length(inputs) == 216
    assert MapSet.size(visited) == 587
  end

  # Absolute counters do not enter guard decisions. Compare both exact deltas
  # on every edge before collapsing the counters for the visited set.
  defp abstract(s), do: Map.drop(s, [:card_rev, :material_rev])

  defp bfs(queue, seen, inputs) do
    case :queue.out(queue) do
      {:empty, _} ->
        seen

      {{:value, s}, rest} ->
        {queue, seen} =
          Enum.reduce(inputs, {rest, seen}, fn {cmd, phases, f}, {q, v} = acc ->
            expected =
              cond do
                s.phase in [:completed, :cancelled] -> {:refused, :terminal_phase, s}
                not f.rev_matches -> {:refused, :stale_revision, s}
                s.phase not in phases -> {:refused, :invalid_phase, s}
                true -> expected(cmd, s, f)
              end

            actual = H.step(s, cmd, f)
            if actual != expected, do: flunk(inspect({s, cmd, f, expected, actual}))

            case expected do
              {:ok, next, _} ->
                key = abstract(next)
                if MapSet.member?(v, key), do: acc, else: {:queue.in(next, q), MapSet.put(v, key)}

              _ ->
                acc
            end
          end)

        bfs(queue, seen, inputs)
    end
  end

  defp expected(cmd, s, f) do
    case transition(cmd, s, f) do
      reason when is_atom(reason) ->
        {:refused, reason, s}

      {patch, effects} ->
        next = Map.merge(s, patch)
        m = s.material_rev + if(cmd == :material_shift, do: 1, else: 0)
        c = s.card_rev + if(:publish_card in effects, do: 1, else: 0)
        {:ok, %{next | material_rev: m, card_rev: c}, effects}
    end
  end

  defp assent({:direct_confirm, _, true}), do: :witness_required
  defp assent({:direct_confirm, false, false}), do: :unverified_actor
  defp assent({:direct_confirm, true, false}), do: {:ok, :direct_held}
  defp assent({:witnessed_confirm, true, true}), do: {:ok, :witnessed_held}
  defp assent({:witnessed_confirm, _, _}), do: :invalid_witness

  defp transition(:open_invite, _, f) do
    if f.actor_is_steward_or_scribe, do: {%{phase: :invited}, [:publish_card]}, else: :unauthorized
  end

  defp transition(:record_delivery_quorum, s, _) do
    {%{sufficient_delivery: s.sufficient_delivery or s.cutoff_decision == :cutoff_pending}, []}
  end

  defp transition(:claim_steward, %{phase: :scaled_down, cutoff_decision: :cutoff_pending}, _),
    do: :invalid_phase

  defp transition(:claim_steward, s, f) do
    with {:ok, o} <- assent(f.confirm_mode) do
      late = s.cutoff_decision != :cutoff_pending

      cond do
        not f.distinct_from_backup ->
          :role_conflict

        late and not f.offline_notice_actor_valid ->
          :missing_offline_notice

        true ->
          {%{phase: :claimed, steward: o, fallback: :no_fallback},
           if(late, do: [:publish_card, :notify_offline_holders], else: [:publish_card])}
      end
    end
  end

  defp transition(:claim_backup, %{backup: b}, _) when b != :unoccupied, do: :backup_already_held

  defp transition(:claim_backup, s, f) do
    with {:ok, o} <- assent(f.confirm_mode) do
      if f.distinct_from_steward, do: {%{backup: o}, backup_effects(s)}, else: :role_conflict
    end
  end

  defp transition(:withdraw_steward, s, f) do
    cond do
      not f.actor_can_withdraw_steward -> :unauthorized
      s.phase == :backup_active -> fallback(:event_night_unfilled)
      s.cutoff_decision != :cutoff_pending -> fallback(:late_withdrawal)
      true -> {%{phase: :invited, steward: :unoccupied}, [:publish_card, :reopen_invite_prompt]}
    end
  end

  defp transition(:promote_backup_to_steward, s, f) do
    cond do
      s.fallback != :late_withdrawal ->
        :not_late_withdrawal

      s.backup == :unoccupied ->
        :backup_missing

      true ->
        with {:ok, o} <- assent(f.confirm_mode) do
          cond do
            not f.assenting_member_is_current_backup ->
              :not_current_backup

            not f.offline_notice_actor_valid ->
              :missing_offline_notice

            true ->
              {%{phase: :claimed, steward: o, backup: :unoccupied, fallback: :no_fallback},
               [:publish_card, :notify_offline_holders]}
          end
        end
    end
  end

  defp transition(:withdraw_backup, s, f) do
    cond do
      s.backup == :unoccupied -> :backup_missing
      not f.actor_can_withdraw_backup -> :unauthorized
      true -> {%{backup: :unoccupied}, backup_effects(s)}
    end
  end

  defp transition(:cutoff_tick, s, f) do
    cond do
      s.cutoff_decision != :cutoff_pending -> :cutoff_already_settled
      not f.clock_at_or_past_cutoff -> :too_early
      s.phase == :claimed -> {%{cutoff_decision: :cutoff_claimed}, []}
      s.sufficient_delivery -> cutoff_fallback(:unclaimed_at_cutoff)
      true -> {%{cutoff_decision: :cutoff_undelivered_alerted}, [:alert_maintainer_undelivered]}
    end
  end

  defp transition(:t24_finalize_tick, s, f) do
    cond do
      s.cutoff_decision != :cutoff_undelivered_alerted -> :not_awaiting_finalization
      not f.clock_at_or_past_t24 -> :too_early
      true -> cutoff_fallback(:undelivered_at_cutoff)
    end
  end

  defp transition(:material_shift, _, f) do
    reset = %{steward: :unoccupied, backup: :unoccupied, sufficient_delivery: false}

    cond do
      not f.actor_is_maintainer_or_scribe ->
        :unauthorized

      f.new_cutoff_passed ->
        {patch, effects} = cutoff_fallback(:late_material_shift)
        {Map.merge(patch, reset), effects}

      true ->
        {Map.merge(reset, %{
           phase: :invited,
           cutoff_decision: :cutoff_pending,
           fallback: :no_fallback
         }), [:publish_card, :reprompt_new_revision]}
    end
  end

  defp transition(cmd, s, f) when cmd in [:report_steward_no_show, :report_active_backup_no_show] do
    cond do
      not f.actor_is_steward_or_scribe ->
        :unauthorized

      not f.event_window_open ->
        :event_window_closed

      cmd == :report_active_backup_no_show or s.backup == :unoccupied ->
        fallback(:event_night_unfilled)

      true ->
        {%{phase: :backup_active, steward: s.backup, backup: :unoccupied}, [:publish_card]}
    end
  end

  defp transition(:raise_dispute, _, _), do: {%{disputed: true}, [:notify_neutral_dispute]}

  defp transition(:complete_handoff, _, f),
    do: if(f.clock_at_or_past_event_start, do: {%{phase: :completed}, []}, else: :too_early)

  defp transition(:cancel_handoff, _, f),
    do:
      if(f.actor_is_maintainer_or_scribe,
        do: {%{phase: :cancelled}, [:publish_card]},
        else: :unauthorized
      )

  defp backup_effects(%{phase: :claimed}), do: [:publish_card]
  defp backup_effects(_), do: []

  defp fallback(reason),
    do:
      {%{phase: :scaled_down, steward: :unoccupied, fallback: reason},
       [:publish_card, :alert_fallback]}

  defp cutoff_fallback(reason),
    do:
      {%{phase: :scaled_down, cutoff_decision: :cutoff_scaled_down, fallback: reason},
       [:publish_card, :alert_fallback]}
end
