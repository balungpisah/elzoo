defmodule Mix.Tasks.Check do
  @moduledoc """
  Run the full check. Three opt-in forms exist: `--affected BASE` runs only the consumers that a change
  can affect, and `--part root-a|root-b|aggregate|consumers-db|consumers` runs one of five disjoint parts of
  the full check, so that CI can run them at the same time. The five parts together run exactly the
  tests of the full check. The root-a part runs one shard at a time (`--part root-a --shard I/K`), with the Ash spike in shard 1.
  The aggregate part runs one shard at a time, `--part aggregate --shard I/K`
  (ELZ-542): `K` must equal the count of `Elzoo.CheckSelection.aggregate_shards/1` and `I` must be in `1..K`,
  and shard 1 also runs the whole-catalogue test. `--piece BASE` is the small gate of a Piece-only change: format, compile,
  ledger, the Registry, the classifier guard `scripts/test-ci-change-class.py` (ELZ-224), the tests of the
  changed Pieces and their dependants, all ordinary root tests in `test/` (declared as depending on all Pieces), and the per-ID consumers of the
  affected ready IDs. The aggregate shards, whole-catalogue test and Ash spike remain outside the selected gate.
  One of the root tests plans the export of every ready Piece into one destination. Each ready Piece that the change touches and that has no
  per-ID consumer runs its own tests once in a copied consumer of its own (ELZ-463: also one that was ready
  at the base; affected mode does the same for its diff), unless its change since the base is prose only
  (`Elzoo.CheckSelection.prose_only_piece?/3`: only its README and the prose fields of its `piece.json`, with
  its catalogue row unchanged); a skipped Piece is named in the log and its Piece tests still run. It refuses any
  other change.
  """

  use Mix.Task

  @shortdoc "Compile Cure, run runtime checks, and print the acceptance marker"
  # Half the 40-minute root-a job limit.
  @root_a_budget_ms 1_200_000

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

        ["--part", "aggregate", "--shard", spec] ->
          # ELZ-542: refused before any stage when the count or the index does not fit the partition. A malformed
          # value is refused before the Registry is loaded.
          unless Regex.match?(~r/\A[1-9][0-9]*\/[1-9][0-9]*\z/, spec),
            do:
              Mix.raise(
                "mix check --part aggregate refuses: malformed --shard #{inspect(spec)}: " <>
                  "expected I/K with positive integers"
              )

          case Elzoo.CheckSelection.aggregate_part(Elzoo.Registry.load!(), spec) do
            {:ok, shard} -> {nil, shard, nil}
            {:error, reason} -> Mix.raise("mix check --part aggregate refuses: #{reason}")
          end

        ["--part", "root-a", "--shard", spec] ->
          case Elzoo.CheckSelection.root_a_part(spec) do
            {:ok, shard} -> {nil, shard, nil}
            {:error, reason} -> Mix.raise("mix check --part root-a refuses: #{reason}")
          end

        ["--part", "root-a"] ->
          Mix.raise("mix check --part root-a needs --shard I/K (ELZ-543)")

        ["--part", "aggregate"] ->
          Mix.raise(
            "mix check --part aggregate needs --shard I/K (ELZ-542); the aggregate part runs one shard at a time"
          )

        ["--part", part] ->
          if part in Elzoo.CheckSelection.parts(),
            do: {nil, part, nil},
            else:
              Mix.raise(
                "unknown part #{inspect(part)}; expected one of #{Enum.join(Elzoo.CheckSelection.parts(), ", ")}"
              )

        _ ->
          Mix.raise(
            "usage: mix check [--affected BASE | --part root-b|consumers-db|consumers | " <>
              "--part root-a|aggregate --shard I/K | --piece BASE]; use mix test for a targeted run"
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
    if is_nil(piece_changes) and Elzoo.CheckSelection.ash_spike?(part),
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
          if is_map(part), do: part, else: Elzoo.CheckSelection.part(part)

        is_nil(base) ->
          Elzoo.CheckSelection.full(registry)

        true ->
          Elzoo.CheckSelection.from_git(registry, base)
      end

    Elzoo.CheckSelection.announce(selection)

    test_args = Elzoo.CheckSelection.test_args(selection)

    if piece_changes, do: Elzoo.CheckSelection.validate_piece_test_args!(selection, test_args)

    System.at_exit(fn status ->
      if status == 0, do: Mix.shell().info(Elzoo.CheckSelection.success_marker(selection))
    end)

    for {name, command, args} <- Elzoo.CheckSelection.guards(selection),
        do: stage(started, name, fn -> run_guard(name, command, args) end)

    suite_started = System.monotonic_time(:millisecond)

    stage(started, if(piece_changes, do: "piece_suite", else: "root_suite"), fn ->
      Mix.Task.run("test", test_args)
    end)

    report_root_a_budget(selection, System.monotonic_time(:millisecond) - suite_started)
  end

  defp report_root_a_budget(%{part: "root-a", shard: shard, count: count, dirs: dirs}, elapsed)
       when elapsed > @root_a_budget_ms do
    seconds = :erlang.float_to_binary(elapsed / 1000, decimals: 3)
    budget = div(@root_a_budget_ms, 1000)
    line = "ELZOO ROOT A SHARD OVER BUDGET #{shard}/#{count}: #{seconds} s > #{budget} s"
    Mix.shell().info(line)
    Mix.shell().info("Piece directories: #{Enum.join(dirs, ", ")}")

    Mix.shell().info(
      "Lower root_shard_size or add a directory to root_heavy in test/support/aggregate_shards.json."
    )

    Mix.shell().info("::warning title=Root-a shard over budget::#{line}")

    if summary = System.get_env("GITHUB_STEP_SUMMARY"),
      do: File.write(summary, line <> "\n", [:append])

    :ok
  end

  defp report_root_a_budget(_selection, _elapsed), do: :ok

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
