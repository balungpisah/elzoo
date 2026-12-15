# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.HumanCommitment do
  @moduledoc "Pure commitment transitions. The caller supplies verified facts and serializes updates."
  @core :"Cure.Elzoo.HumanCommitment"
  @phases ~w(draft invited claimed scaled_down backup_active completed cancelled)a
  @cutoffs ~w(cutoff_pending cutoff_claimed cutoff_scaled_down cutoff_undelivered_alerted)a
  @slots ~w(unoccupied direct_held witnessed_held)a
  @fallbacks ~w(no_fallback unclaimed_at_cutoff undelivered_at_cutoff late_withdrawal late_material_shift event_night_unfilled)a
  @reasons ~w(terminal_phase stale_revision invalid_phase unauthorized missing_offline_notice backup_already_held backup_missing role_conflict not_current_backup not_late_withdrawal cutoff_already_settled not_awaiting_finalization too_early event_window_closed)a
  @effects ~w(publish_card alert_fallback notify_offline_holders reopen_invite_prompt alert_maintainer_undelivered reprompt_new_revision notify_neutral_dispute)a
  @commands %{
    open_invite: [:actor_is_steward_or_scribe],
    record_delivery_quorum: [],
    claim_steward: [:confirm_mode, :distinct_from_backup, :offline_notice_actor_valid],
    claim_backup: [:confirm_mode, :distinct_from_steward],
    withdraw_steward: [:actor_can_withdraw_steward],
    promote_backup_to_steward: [
      :confirm_mode,
      :assenting_member_is_current_backup,
      :offline_notice_actor_valid
    ],
    withdraw_backup: [:actor_can_withdraw_backup],
    cutoff_tick: [:clock_at_or_past_cutoff],
    t24_finalize_tick: [:clock_at_or_past_t24],
    material_shift: [:actor_is_maintainer_or_scribe, :new_cutoff_passed],
    report_steward_no_show: [:actor_is_steward_or_scribe, :event_window_open],
    report_active_backup_no_show: [:actor_is_steward_or_scribe, :event_window_open],
    raise_dispute: [],
    complete_handoff: [:clock_at_or_past_event_start],
    cancel_handoff: [:actor_is_maintainer_or_scribe]
  }
  # Generate only the fixed ABI vocabulary at compile time.
  @tags Map.new(
          @phases ++ @cutoffs ++ @slots ++ @fallbacks ++ @reasons ++ @effects ++ Map.keys(@commands),
          fn name ->
            {name, String.to_atom("Hc" <> Macro.camelize(Atom.to_string(name)))}
          end
        )
  @names Map.new(@tags, fn {name, tag} -> {tag, name} end)
  @confirm_reasons %{
    PgWitnessRequired: :witness_required,
    PgUnverifiedActor: :unverified_actor,
    PgInvalidWitness: :invalid_witness
  }

  def initial do
    %{
      phase: :draft,
      sufficient_delivery: false,
      cutoff_decision: :cutoff_pending,
      steward: :unoccupied,
      backup: :unoccupied,
      disputed: false,
      fallback: :no_fallback,
      material_rev: 1,
      card_rev: 0
    }
  end

  @doc "Applies a command with explicit facts. A refusal returns the original state without effects."
  def step(state, command, %{rev_matches: fresh} = facts)
      when is_boolean(fresh) and is_map_key(@commands, command) do
    with {:ok, encoded} <- encode_state(state),
         {:ok, cmd} <- encode_command(command, facts) do
      case apply(@core, :decide, [encoded, cmd, fresh]) do
        {:HcRefused, {:HcConfirmation, reason}} ->
          {:refused, Map.fetch!(@confirm_reasons, reason), state}

        {:HcRefused, reason} ->
          {:refused, Map.fetch!(@names, reason), state}

        {:HcAccepted, next, plan} ->
          edition =
            apply(@core, :publish, [plan, state.material_rev, state.card_rev, state.disputed])

          accepted(next, edition)
      end
    end
  end

  def step(_, _, _), do: {:error, :invalid_command}

  defp encode_state(
         %{
           phase: p,
           sufficient_delivery: q,
           cutoff_decision: cut,
           steward: s,
           backup: b,
           disputed: d,
           fallback: f,
           material_rev: m,
           card_rev: c
         } = state
       )
       when map_size(state) == 9 and p in @phases and is_boolean(q) and cut in @cutoffs and
              s in @slots and b in @slots and (p != :backup_active or b == :unoccupied) and
              is_boolean(d) and f in @fallbacks and
              is_integer(m) and m >= 1 and is_integer(c) and c >= 0 do
    {:ok, {:HcState, {:HcCore, @tags[p], q, @tags[cut], @tags[s], @tags[b], @tags[f]}, m, c, d}}
  end

  defp encode_state(_), do: {:error, :invalid_state}

  defp encode_command(command, facts) do
    case @commands[command] do
      [] ->
        {:ok, @tags[command]}

      keys ->
        Enum.reduce_while(keys, [@tags[command]], fn key, acc ->
          case fact(key, Map.get(facts, key)) do
            {:ok, value} -> {:cont, [value | acc]}
            {:error, _} -> {:halt, :invalid}
          end
        end)
        |> case do
          :invalid -> {:error, :invalid_command}
          parts -> {:ok, parts |> Enum.reverse() |> List.to_tuple()}
        end
    end
  end

  defp fact(:confirm_mode, value), do: Elzoo.ProvenanceGate.encode_mode(value)
  defp fact(:offline_notice_actor_valid, nil), do: {:ok, false}
  defp fact(_, value) when is_boolean(value), do: {:ok, value}
  defp fact(_, _), do: {:error, :invalid_fact}

  defp accepted({:HcCore, p, q, cut, s, b, f}, {:HcEdition, m, c, d, effects}) do
    state = %{
      phase: Map.fetch!(@names, p),
      sufficient_delivery: q,
      cutoff_decision: Map.fetch!(@names, cut),
      steward: Map.fetch!(@names, s),
      backup: Map.fetch!(@names, b),
      fallback: Map.fetch!(@names, f),
      disputed: d,
      material_rev: m,
      card_rev: c
    }

    {:ok, state, Enum.map(effects, &Map.fetch!(@names, &1))}
  end
end
