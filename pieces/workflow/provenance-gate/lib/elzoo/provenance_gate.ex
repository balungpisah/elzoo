# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ProvenanceGate do
  @moduledoc "Pure clearance and assent decisions over host-verified facts."
  @core :"Cure.Elzoo.ProvenanceGate"
  @sources %{
    human_entered: :PgHumanEntered,
    computed_from_human: :PgComputedFromHuman,
    system_recorded: :PgSystemRecorded,
    ai_extracted_human_confirmed: :PgAiExtractedHumanConfirmed,
    ai_inferred: :PgAiInferred
  }
  @decoded Map.new(@sources, fn {name, tag} -> {tag, name} end)
  @kinds %{deterministic_rule: :PgDeterministicRule, advisory_flag: :PgAdvisoryFlag}

  def check_gate(kind, source) when is_map_key(@kinds, kind) and is_map_key(@sources, source) do
    case apply(@core, :check_gate, [@kinds[kind], @sources[source]]) do
      :PgGateAllowed -> :allowed
      {:PgGateRefused, :PgAiClearForbidden} -> {:refused, :ai_clear_forbidden}
    end
  end

  def check_gate(_, _), do: {:error, :invalid_gate_input}

  @doc "Checks {:direct_confirm, verified, requires_witness} or {:witnessed_confirm, authorized, distinct}."
  def confirm_mode_decision(mode) do
    with {:ok, input} <- encode_mode(mode) do
      case apply(@core, :confirm_mode_decision, [input]) do
        {:PgAllowed, :PgDirectHeld, :PgHumanEntered} ->
          {:allowed, :direct_held, :human_entered}

        {:PgAllowed, :PgWitnessedHeld, :PgHumanEntered} ->
          {:allowed, :witnessed_held, :human_entered}

        {:PgRefused, :PgWitnessRequired} ->
          {:refused, :witness_required}

        {:PgRefused, :PgUnverifiedActor} ->
          {:refused, :unverified_actor}

        {:PgRefused, :PgInvalidWitness} ->
          {:refused, :invalid_witness}
      end
    end
  end

  @doc false
  def encode_mode({:direct_confirm, a, b}) when is_boolean(a) and is_boolean(b),
    do: {:ok, {:PgDirectConfirm, a, b}}

  def encode_mode({:witnessed_confirm, a, b}) when is_boolean(a) and is_boolean(b),
    do: {:ok, {:PgWitnessedConfirm, a, b}}

  def encode_mode(_), do: {:error, :invalid_confirm_mode}

  def resolve_slot_provenance(source) when is_map_key(@sources, source),
    do: Map.fetch!(@decoded, apply(@core, :resolve_slot_provenance, [@sources[source]]))

  def resolve_slot_provenance(_), do: {:error, :invalid_provenance}

  def resolve_slot_provenances(slots) when is_map(slots) and not is_struct(slots) do
    Enum.reduce_while(slots, %{}, fn {key, source}, acc ->
      case resolve_slot_provenance(source) do
        {:error, _} = error -> {:halt, error}
        resolved -> {:cont, Map.put(acc, key, resolved)}
      end
    end)
  end

  def resolve_slot_provenances(_), do: {:error, :invalid_provenance}

  def validate_epistemic(tag) when tag in [:reported, :observed, :verified, :disputed, :corrected],
    do: :ok

  def validate_epistemic(_), do: {:error, :invalid_epistemic_state}
end
