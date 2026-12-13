# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.PiecePlanningReferencesTest do
  @moduledoc """
  The frozen planning and work-record files of the repository are part of no Source Bundle, so no file of a
  Piece may cite them: a copied Contract stands on its own README, piece.json, code and tests.
  """
  use ExUnit.Case, async: true

  @forbidden ~r{(?<![A-Za-z0-9_.-])(?:docs/(?:work|plans)(?![A-Za-z0-9_.-])|(?:PLAN|GATES)\.md(?![A-Za-z0-9_-])|gates/)}

  test "the pattern finds each frozen planning reference and nothing else" do
    cited = ~w[docs/work/X.md ../../docs/plans/x.json `docs/work` (PLAN.md) GATES.md ./gates/g]
    for text <- cited, do: assert(Regex.match?(@forbidden, text), text)

    other = ~w[docs/workflow.md docs/architecture.md aggregates/ MY_PLAN.md PLAN.mdx delegates/x]
    for text <- other, do: refute(Regex.match?(@forbidden, text), text)
  end

  test "no file under pieces/ cites a frozen planning file" do
    files = "pieces/**" |> Path.wildcard(match_dot: true) |> Enum.filter(&File.regular?/1)
    assert length(files) > 100

    hits =
      for file <- files,
          {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(@forbidden, line),
          do: "#{file}:#{number}: #{String.trim(line)}"

    assert hits == [],
           "Piece files cite frozen planning files; inline the binding text from code and tests or drop " <>
             "the reference:\n" <> Enum.join(hits, "\n")
  end
end
