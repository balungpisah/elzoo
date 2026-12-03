defmodule Mix.Tasks.Check do
  @moduledoc """
  Run the full check. Three opt-in forms exist: `--affected BASE` runs only the consumers that a change
  can affect, and `--part root-a|root-b|aggregate|consumers-db|consumers` runs one of five disjoint parts of
  the full check, so that CI can run them at the same time. The five parts together run exactly the
  tests of the full check. `--piece BASE` is the small gate of a Piece-only change: format, compile,
  ledger, the Registry, the classifier guard `scripts/test-ci-change-class.py` (ELZ-224), and the tests of the changed Pieces, their dependants, the root tests that read
  the index and the per-ID consumers of the affected ready IDs. One of the root tests plans the export
  of every ready Piece into one destination. Each ready Piece that the change touches and that has no
  per-ID consumer runs its own tests once in a copied consumer of its own (ELZ-463: also one that was ready
  at the base; affected mode does the same for its diff). It refuses any other change.
  """

  use Mix.Task

  @shortdoc "Compile Cure, run runtime checks, and print the acceptance marker"

  @impl Mix.Task
  def run(args) do
    {base, part, piece_base} =
      case args do
        [] ->
          {nil, nil, nil}

        ["--affected", base] ->
          {base, nil, nil}

        ["--piece", base] ->
          {nil, nil, base}

        ["--part", part] ->
          if part in Elzoo.CheckSelection.parts(),
            do: {nil, part, nil},
            else:
              Mix.raise(
                "unknown part #{inspect(part)}; expected one of #{Enum.join(Elzoo.CheckSelection.parts(), ", ")}"
              )

        _ ->
          Mix.raise(
            "usage: mix check [--affected BASE | --part root-a|root-b|aggregate|consumers-db|consumers | --piece BASE]; " <>
              "use mix test for a targeted run"
          )
      end

    # The small gate refuses before any stage when a changed path is outside the Piece-only class.
    piece_changes =
      if piece_base do
        case Elzoo.CheckSelection.piece_changes(piece_base) do
          {:ok, changes} ->
            changes

          {:error, reason} ->
            Mix.raise(
              "mix check --piece refuses: #{reason}. The small gate takes only a Piece-only change " <>
                "(scripts/ci-change-class.py); run mix check for this change"
            )
        end
      end

    started = System.monotonic_time(:millisecond)

    stage(started, "format", fn -> Mix.Task.run("format", ["--check-formatted"]) end)
    stage(started, "compile", fn -> Mix.Task.run("compile", ["--warnings-as-errors"]) end)
    stage(started, "ledger", fn -> Mix.Task.run("elzoo.ledger", ["--check"]) end)
    # The Ash spike belongs only to root-a; the other parts run beside it.
    # The small gate does not run it either (see the LIMIT line of its report).
    if is_nil(piece_changes) and (is_nil(part) or part == "root-a"),
      do: stage(started, "ash_spike", fn -> Mix.Task.run("elzoo.ash_spike", []) end)

    registry = stage(started, "registry_load", fn -> Elzoo.Registry.load!() end)

    selection =
      cond do
        piece_changes ->
          # As for a part: the consumer inventory is validated against the registry first.
          _ = Elzoo.CheckSelection.full(registry)
          Elzoo.CheckSelection.piece(registry, piece_changes)

        part ->
          # The full selection validates the consumer inventory against the registry (it raises on a
          # mismatch); a part must not skip that check.
          _ = Elzoo.CheckSelection.full(registry)
          Elzoo.CheckSelection.part(part)

        is_nil(base) ->
          Elzoo.CheckSelection.full(registry)

        true ->
          Elzoo.CheckSelection.from_git(registry, base)
      end

    Mix.shell().info(Elzoo.CheckSelection.report(selection))

    if line = Elzoo.CheckSelection.over_budget_line(selection) do
      Mix.shell().info(line)
      if System.get_env("GITHUB_ACTIONS") == "true", do: Mix.shell().info("::warning::" <> line)
    end

    System.at_exit(fn status ->
      if status == 0, do: Mix.shell().info(Elzoo.CheckSelection.success_marker(selection))
    end)

    for {name, command, args} <- Elzoo.CheckSelection.guards(selection),
        do: stage(started, name, fn -> run_guard(name, command, args) end)

    stage(started, if(piece_changes, do: "piece_suite", else: "root_suite"), fn ->
      Mix.Task.run("test", Elzoo.CheckSelection.test_args(selection))
    end)
  end

  # ELZ-224: a guard prints its output and fails the check when it exits non-zero or cannot start.
  defp run_guard(name, command, args) do
    case System.cmd(command, args, stderr_to_stdout: true, into: IO.stream()) do
      {_, 0} ->
        :ok

      {_, status} ->
        Mix.raise("#{name} failed: #{command} #{Enum.join(args, " ")} exited #{status}")
    end
  rescue
    error in ErlangError ->
      Mix.raise("#{name} failed: #{command} could not start: #{inspect(error.original)}")
  end

  # ELZ-045: observation only. A stamp before and after each stage, UTC time plus
  # seconds since `mix check` began (monotonic). It changes no stage or order.
  defp stage(started, name, fun) do
    stamp(started, name, "start")

    try do
      fun.()
    after
      stamp(started, name, "end")
    end
  end

  defp stamp(started, name, edge) do
    elapsed = (System.monotonic_time(:millisecond) - started) / 1000

    Mix.shell().info(
      "ELZOO STAGE #{name} #{edge} utc=#{DateTime.utc_now() |> DateTime.to_iso8601()} " <>
        "elapsed=#{:erlang.float_to_binary(elapsed, decimals: 1)}"
    )
  end
end
