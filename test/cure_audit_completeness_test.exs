# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CureAuditCompletenessTest do
  use ExUnit.Case, async: true

  @cure_files Path.wildcard("pieces/**/cure/**/*.cure") |> Enum.sort()
  @roots Mix.Project.config()
         |> Keyword.get(:cure_paths, ["cure"])
         |> Enum.map(&Path.expand/1)
         |> Enum.uniq()
  @extern_allowed_files MapSet.new(["pieces/integration/cure-json/cure/elzoo/adapter.cure"])
  @empty_report_fields [:holes, :unresolved, :unaudited, :opaque, :not_proven_total]

  test "catalogue Cure discovery covers every .cure file under pieces/ and extern allowlist is live" do
    discovered = Path.wildcard("pieces/**/*.cure") |> Enum.sort()
    refute discovered == []
    assert discovered == @cure_files

    for allowed <- @extern_allowed_files do
      assert allowed in @cure_files, "allowlisted @extern file missing from catalogue: #{allowed}"
    end
  end

  for rel_path <- @cure_files do
    test "audits #{rel_path} through check_source, TrustClosure, and Audit.Ledger" do
      abs_path = Path.expand(unquote(rel_path))
      source = File.read!(abs_path)

      assert {:ok, report, expanded} = audit_source(source, abs_path, @roots),
             "Cure audit pipeline failed for #{unquote(rel_path)}"

      violations = audit_violations(unquote(rel_path), report, expanded)

      assert violations == [],
             "Cure audit violations for #{unquote(rel_path)}: #{inspect(violations)}"
    end
  end

  describe "audit negative controls" do
    test "rejects an unauthorized @extern in a non-allowlisted module" do
      source = """
      mod Elzoo.AuditNegExtern
        @extern(Elixir.Jason, :encode!, 1)
        fn encode_string(value: String) -> String
      end
      """

      assert {:ok, report, expanded} =
               audit_source(source, Path.expand("audit_neg_extern.cure"), @roots)

      violations =
        audit_violations("pieces/test/neg/cure/elzoo/audit_neg_extern.cure", report, expanded)

      assert {:axioms, [_ | _]} = List.keyfind(violations, :axioms, 0)
    end

    test "rejects a transitive @extern imported from Elzoo.Adapter via TrustClosure" do
      source = """
      mod Elzoo.AuditNegImportedExtern
        use Elzoo.Adapter

        fn wrap(value: String) -> String = Elzoo.Adapter.encode(value)
      end
      """

      assert {:ok, report, expanded} =
               audit_source(source, Path.expand("audit_neg_imported_extern.cure"), @roots)

      violations =
        audit_violations(
          "pieces/test/neg/cure/elzoo/audit_neg_imported_extern.cure",
          report,
          expanded
        )

      assert {:axioms, [_ | _]} = List.keyfind(violations, :axioms, 0)
    end

    test "rejects an unfilled proof hole" do
      source = """
      mod Elzoo.AuditNegHole
        fn unfinished(value: Int) -> Int = ?todo
      end
      """

      assert {:ok, report, expanded} =
               audit_source(source, Path.expand("audit_neg_hole.cure"), @roots)

      violations =
        audit_violations("pieces/test/neg/cure/elzoo/audit_neg_hole.cure", report, expanded)

      assert {:holes, [_ | _]} = List.keyfind(violations, :holes, 0)
    end

    test "rejects an opaque type on the module trust surface" do
      source = """
      mod Elzoo.AuditNegOpaque
        opaque type Hidden

        fn pass(value: Hidden) -> Hidden = value
      end
      """

      assert {:ok, report, expanded} =
               audit_source(source, Path.expand("audit_neg_opaque.cure"), @roots)

      violations =
        audit_violations("pieces/test/neg/cure/elzoo/audit_neg_opaque.cure", report, expanded)

      assert {:opaque, [_ | _]} = List.keyfind(violations, :opaque, 0)
    end

    test "rejects a function not proven total" do
      source = """
      mod Elzoo.AuditNegPartial
        fn spin(n: Int) -> Int = spin(n)
      end
      """

      assert {:ok, report, expanded} =
               audit_source(source, Path.expand("audit_neg_partial.cure"), @roots)

      violations =
        audit_violations("pieces/test/neg/cure/elzoo/audit_neg_partial.cure", report, expanded)

      assert {:not_proven_total, [_ | _]} = List.keyfind(violations, :not_proven_total, 0)
    end
  end

  defp audit_source(source, path, roots) do
    with {:ok, env} <- Cure.Compiler.check_source(source, file: path, source_roots: roots),
         {:ok, expanded, _paths} <- Cure.Audit.TrustClosure.expand(env, path, source_roots: roots) do
      {:ok, Cure.Audit.Ledger.audit_env(expanded), expanded}
    end
  end

  defp audit_violations(rel_path, report, expanded, extern_allowed \\ @extern_allowed_files) do
    field_violations =
      for key <- @empty_report_fields,
          entries = Map.fetch!(report, key),
          entries != [],
          do: {key, entries}

    absurd_violations =
      if report.absurd == 0, do: [], else: [{:absurd, report.absurd}]

    axiom_violations =
      if MapSet.member?(extern_allowed, rel_path) do
        foreign =
          Enum.reject(report.axioms, &(Cure.Elab.Name.owner(&1.via) == expanded.module_owner))

        []
        |> maybe_add(report.axioms == [], {:missing_declared_extern, rel_path})
        |> maybe_add(length(report.axioms) > 1, {:unexpected_extra_axioms, report.axioms})
        |> maybe_add(foreign != [], {:imported_axioms, foreign})
      else
        maybe_add([], report.axioms != [], {:axioms, report.axioms})
      end

    field_violations ++ absurd_violations ++ axiom_violations
  end

  defp maybe_add(list, true, item), do: list ++ [item]
  defp maybe_add(list, false, _item), do: list
end
