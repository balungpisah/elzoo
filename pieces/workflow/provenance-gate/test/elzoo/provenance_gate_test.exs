# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ProvenanceGateTest do
  use ExUnit.Case, async: true
  alias Elzoo.ProvenanceGate, as: Gate

  test "all gate pairs and slot sources, including manual edits" do
    for source <- [:reported, :observed, :verified, :disputed, :corrected],
        do: assert(:ok == Gate.validate_epistemic(source))

    for other <- [:upheld, :scaled_down, "verified", nil] do
      assert {:error, :invalid_epistemic_state} = Gate.validate_epistemic(other)
    end

    humans = [:human_entered, :computed_from_human, :system_recorded]

    for source <- humans ++ [:ai_extracted_human_confirmed, :ai_inferred] do
      expected = if source in humans, do: :allowed, else: {:refused, :ai_clear_forbidden}
      assert Gate.check_gate(:deterministic_rule, source) == expected
      assert :allowed == Gate.check_gate(:advisory_flag, source)
      resolved = if source == :ai_inferred, do: :ai_extracted_human_confirmed, else: source
      assert Gate.resolve_slot_provenance(source) == resolved
    end

    assert {:error, :invalid_gate_input} = Gate.check_gate(:advisory_flag, :unknown)
    assert {:error, :invalid_gate_input} = Gate.check_gate(:unknown, :human_entered)

    assert {:error, :invalid_provenance} =
             Gate.resolve_slot_provenances(%{a: :ai_inferred, b: :unknown})

    assert %{} == Gate.resolve_slot_provenances(%{})
    Code.eval_file("../../examples/provenance_gate.exs", __DIR__)
  end

  test "all direct and witnessed combinations and malformed facts" do
    for verified <- [true, false], required <- [true, false] do
      expected =
        cond do
          required -> {:refused, :witness_required}
          verified -> {:allowed, :direct_held, :human_entered}
          true -> {:refused, :unverified_actor}
        end

      assert Gate.confirm_mode_decision({:direct_confirm, verified, required}) == expected

      witnessed =
        if verified and required,
          do: {:allowed, :witnessed_held, :human_entered},
          else: {:refused, :invalid_witness}

      assert Gate.confirm_mode_decision({:witnessed_confirm, verified, required}) == witnessed
    end

    assert {:error, :invalid_confirm_mode} = Gate.confirm_mode_decision({:direct_confirm, 1, false})
  end

  @path Path.expand("../../cure/elzoo/provenance_gate.cure", __DIR__)
  @source File.read!(@path)
  @roots Mix.Project.config() |> Keyword.get(:cure_paths, ["cure"]) |> Enum.map(&Path.expand/1)
  @opts [warnings_as_errors: true, source_roots: @roots]

  test "production laws and decisions have a closed trust audit" do
    assert {:ok, env} = Cure.Compiler.check_source(@source, @opts)
    assert {:ok, expanded, _} = Cure.Audit.TrustClosure.expand(env, @path, source_roots: @roots)
    report = Cure.Audit.Ledger.audit_env(expanded)

    for key <- [:axioms, :holes, :unresolved, :unaudited, :opaque, :not_proven_total],
        do: assert(Map.fetch!(report, key) == [])

    assert report.absurd == 0

    assert length(
             Regex.scan(~r/@total true\s+@reducible\s+fn \w+\([^\n]* -> Equivalent\(/, @source)
           ) == 3
  end

  test "false law, wrong result type and unfinished proof fail compilation" do
    for {from, to, reason} <- [
          {"PgAiInferred() -> PgGateRefused(PgAiClearForbidden())",
           "PgAiInferred() -> PgGateAllowed()", :conversion_failure},
          {"_ -> source", "_ -> PgVerified()", :foreign_ctor},
          {"reflexive(PgHumanEntered())", "?unfinished", :unfilled_hole}
        ] do
      assert String.contains?(@source, from)

      source =
        @source
        |> String.replace("mod Elzoo.ProvenanceGate", "mod Elzoo.PgNegative")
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

  test "compiled operator runs in a fresh VM without the Cure compiler" do
    script = """
    :non_existing = :code.which(Cure.Compiler)
    {:refused, :ai_clear_forbidden} = #{inspect(Gate)}.check_gate(:deterministic_rule, :ai_inferred)
    {:allowed, :direct_held, :human_entered} = #{inspect(Gate)}.confirm_mode_decision({:direct_confirm, true, false})
    :human_entered = #{inspect(Gate)}.resolve_slot_provenance(:human_entered)
    """

    ebin = Gate |> :code.which() |> List.to_string() |> Path.dirname()

    assert {_, 0} =
             System.cmd("elixir", ["-pa", ebin, "-e", script],
               stderr_to_stdout: true,
               env: [{"ERL_LIBS", nil}]
             )
  end
end
