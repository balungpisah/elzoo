# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckSelection do
  @moduledoc "Selection of consumer tests and disjoint full-check parts."

  # This is the existing export-test inventory, not every ready Piece. Adding a
  # standalone consumer is a separate evidence change, not a selector side effect.
  @consumer_ids ~w(core/operator core/port core/assembly core/envelope core/edge core/wiring core/selection delivery/idempotency delivery/windowed-idempotency delivery/request-reply delivery/routing delivery/transformation delivery/backpressure delivery/dead-letter delivery/retry-timeout runtime/adapter runtime/host assembly/ingest-json-unit assembly/request-route-retry state/event-log state/checkpoint state/outbox state/scheduler integration/sql workflow/state-machine integration/jobs assembly/durable-job integration/ai-text)

  # The per-ID consumers that need the disposable PostgreSQL database stay together, separately from
  # the aggregate consumer (one database per job); test/export_test.exs asserts that this list equals
  # Elzoo.CureConsumerCase.postgres_consumer_ids/0. ELZ-091 added integration/ai-text: its closure
  # reaches integration/sql through delivery/effect-intent.
  @postgres_consumer_ids ~w(integration/sql integration/jobs assembly/durable-job integration/ai-text state/scheduler)
  # ELZ-582: this database-free per-ID consumer runs in the serial ExportTest
  # lane, after the async suites; it remains in the consumers part.
  @serial_database_free_consumer_ids ~w(assembly/request-route-retry)
  @parts ~w(root-a root-b aggregate consumers-db consumers)

  # ELZ-542: the constants of the aggregate shards; scripts/aggregate-shards.py reads the same file and the same rule.
  @aggregate_shards_file "test/support/aggregate_shards.json"
  # The tags of the aggregate part: one test per shard (`aggregate_shard: I`) and the whole-catalogue test.
  @aggregate_tags ~w(aggregate_shard aggregate_whole)

  # ELZ-129: fixed slow files from the baseline module profile. Root-a keeps the rest and the Ash spike.
  @root_b_tests ~w(test/export_test.exs test/install_configuration_test.exs test/registry_test.exs
                   test/elzoo_take_task_test.exs pieces/assembly/run-engine/test/elzoo/run_engine_test.exs
                   pieces/workflow/context-selection/test/elzoo/context_selection_test.exs
                   pieces/assembly/durable-job/test/elzoo/durable_job_test.exs
                   pieces/delivery/data-stream/test/elzoo/data_stream_copy_test.exs
                   pieces/assembly/http-job/test/elzoo/http_job_test.exs)

  # ELZ-603: conservatively declare every ordinary root test as depending on all Pieces.
  # Pass the directory (not an inventory of files) to Mix, so its normal recursive discovery and ignore
  # rules apply, including for newly added tests. The existing consumer-tag filters still apply.
  # docs/plans/release-plan.json, docs/plans/views.md and docs/plans/dependencies.mmd are read by no ExUnit test:
  # they are frozen historical planning records.
  @piece_root_tests ["test"]

  def consumer_ids, do: @consumer_ids

  # The prose fields of piece.json: no consumer build input (mix.exs, configuration, copied files, closure) reads
  # them. A Git-backed selection skips the own consumer of a Piece whose change is these fields and the README only.
  @prose_fields ~w(contract limits grounding operations)
  # The only files below pieces/<id>/ that a prose-only change may modify.
  @prose_files ~w(README.md piece.json)
  @catalogue "registry/catalogue.json"
  def prose_fields, do: @prose_fields

  # ELZ-463 (#1302): the limit of the copied consumer of its own (the `new_piece_consumer` tests of
  # test/export_test.exs) is 300 s unless this table gives the ID its own. Each entry holds the ID's measured
  # own-consumer total and its limit, both in ms. The limit is the largest of 300 s, the longest limit that
  # one test of the Piece declares and twice the total, rounded up to whole 5 minutes, and at most
  # `@own_consumer_cap_ms`, half of the hosted check-piece job's 120 minutes (`own_consumer_rule/2`); the guard
  # test in test/export_test.exs recomputes it. Each total is the largest of three runs of the ID's own
  # consumer, each alone and one at a time, on the shared 8-core developer host (Elixir 1.20.5, OTP 29.1.3),
  # with `mix test test/export_test.exs --trace --include new_piece_consumer:<ID> --only new_piece_consumer:<ID>`,
  # exit 0 each. The one-minute load did not stay below the 8 cores through any ID's three runs, so the runs
  # are at the lowest load seen; each run gives its commit and its one-minute load at start -> end:
  # - assembly/checked-command: 741.0 s (3f4aa533, 12.1 -> 5.8), 662.6 s (3f4aa533, 5.8 -> 21.3),
  #   519.7 s (3f4aa533, 21.3 -> 6.3).
  # - assembly/run-engine: 1,602.4 s (76520267, 27.4 -> 12.4), 1,147.1 s (76520267, 11.3 -> 7.4),
  #   975.3 s (3f4aa533, 3.3 -> 8.1).
  # - assembly/run-host: 392.9 s (76520267, 12.4 -> 13.5), 356.9 s (76520267, 11.9 -> 11.3),
  #   313.7 s (3f4aa533, 5.2 -> 3.3).
  # - delivery/room: 613.5 s (76520267, 13.8 -> 17.4), 478.6 s (76520267, 28.0 -> 11.9),
  #   335.9 s (3f4aa533, 6.5 -> 5.2).
  # - integration/text-chunking: 15.8 s (76520267, 14.7 -> 13.2), 12.7 s (76520267, 12.3 -> 13.3),
  #   8.3 s (3f4aa533, 6.5 -> 6.0).
  # - state/conversation (after ELZ-547; its PostgreSQL test of 100,000 messages declares 1,500,000 ms):
  #   963.0 s (8e04e2b4, 8.7 -> 12.7), 716.2 s (8e04e2b4, 12.7 -> 6.7), 689.8 s (8e04e2b4, 6.7 -> 7.0).
  # - state/recipe-store: 285.6 s (76520267, 11.7 -> 13.7), 451.3 s (76520267, 13.3 -> 28.0),
  #   191.7 s (3f4aa533, 6.0 -> 6.5).
  # - workflow/skill (its differential test declares timeout :infinity, so its entry rests on the measured
  #   total alone): 96.6 s (76520267, 13.7 -> 14.1), 84.1 s (76520267, 5.1 -> 12.3), 62.2 s (3f4aa533,
  #   6.3 -> 6.5).
  # No hosted check-piece run prints these IDs' own-consumer totals at their current tests; the hosted point of
  # reference is assembly/checked-command's whole Piece suite of 294.6 s in check-piece run 46264697002.
  @own_consumer_default_ms 300_000
  @own_consumer_cap_ms 3_600_000
  @own_consumer_limits %{
    "assembly/checked-command" => %{total_ms: 741_000, limit_ms: 1_800_000},
    "assembly/run-engine" => %{total_ms: 1_602_400, limit_ms: 3_300_000},
    "assembly/run-host" => %{total_ms: 392_900, limit_ms: 900_000},
    "delivery/room" => %{total_ms: 613_500, limit_ms: 1_500_000},
    "integration/text-chunking" => %{total_ms: 15_800, limit_ms: 600_000},
    "state/conversation" => %{total_ms: 963_000, limit_ms: 2_100_000},
    "state/recipe-store" => %{total_ms: 451_300, limit_ms: 1_200_000},
    "workflow/skill" => %{total_ms: 96_600, limit_ms: 300_000}
  }

  def own_consumer_default_ms, do: @own_consumer_default_ms
  def own_consumer_cap_ms, do: @own_consumer_cap_ms
  def own_consumer_limits, do: @own_consumer_limits

  @doc "The own-consumer limit of `id` in ms: its table entry, or the default."
  def own_consumer_limit(id) do
    case @own_consumer_limits do
      %{^id => %{limit_ms: limit}} -> limit
      _ -> @own_consumer_default_ms
    end
  end

  @doc "The rule of the table: the largest of the default, the declared limit and twice the total, up to 5 minutes."
  def own_consumer_rule(declared_ms, total_ms) do
    raw = Enum.max([@own_consumer_default_ms, declared_ms, 2 * total_ms])
    div(raw + 299_999, 300_000) * 300_000
  end

  @doc """
  ELZ-463: the over-budget line of a selection, or nil. A small gate runs the own consumers of the changed IDs
  one after another; when their limits add up to more than the cap, `mix check --piece` prints this line before
  it runs any test, and runs them anyway.
  """
  def over_budget_line(%{new_piece_consumers: ids}) when ids != [] do
    total = ids |> Enum.map(&own_consumer_limit/1) |> Enum.sum()

    if total > @own_consumer_cap_ms,
      do:
        "ELZOO OWN CONSUMERS OVER BUDGET: #{div(total, 1000)} s > #{div(@own_consumer_cap_ms, 1000)} s " <>
          "ids=#{Enum.join(ids, ",")}"
  end

  def over_budget_line(_), do: nil

  @doc """
  ELZ-463: what `mix check` prints about a selection before it runs any test: the report and, when the own
  consumers are over the budget, the over-budget line, with a `::warning::` copy in a hosted run
  (`GITHUB_ACTIONS=true`). The gate runs the selected tests either way.
  """
  def announce(selection, hosted? \\ System.get_env("GITHUB_ACTIONS") == "true") do
    IO.puts(report(selection))

    if line = over_budget_line(selection) do
      IO.puts(line)
      if hosted?, do: IO.puts("::warning::" <> line)
    end

    :ok
  end

  def aggregate_tags, do: @aggregate_tags
  def postgres_consumer_ids, do: @postgres_consumer_ids
  def serial_database_free_consumer_ids, do: @serial_database_free_consumer_ids
  def parts, do: @parts
  def piece_root_tests, do: @piece_root_tests

  @doc """
  One of five disjoint parts of the full check: two root groups, the aggregate consumer,
  PostgreSQL per-ID consumers and database-free per-ID consumers. Together they select exactly
  the tests of the full check; test/export_test.exs checks the partition over the loaded suite.
  """
  def part(part) when part in @parts, do: %{mode: :part, part: part}

  @doc """
  ELZ-542: shard `I` of `K` of the aggregate part, as `mix check --part aggregate --shard I/K` runs it. Returns
  `{:ok, selection}` or `{:error, reason}`: `K` must equal the count of `aggregate_shards/1` and `I` must be in `1..K`.
  """
  def aggregate_part(registry, spec) when is_binary(spec) do
    select_shard(aggregate_shards(registry), spec, "aggregate", "registry", :ids)
  end

  @doc "Select the root-a shard that runs the given Piece directories in the root project."
  def root_a_part(spec, root \\ File.cwd!()) when is_binary(spec) do
    with {:ok, selection} <- select_shard(root_a_shards(root), spec, "root-a", "repository", :dirs) do
      {:ok, Map.put(selection, :root, root)}
    end
  end

  @doc "The Ash spike runs in the full and affected checks and in root-a shard 1."
  def ash_spike?(nil), do: true
  def ash_spike?(%{part: "root-a", shard: 1}), do: true
  def ash_spike?(_part), do: false

  defp select_shard(shards, spec, part, count_source, directory_key) do
    count = length(shards)

    case Regex.run(~r/\A([1-9][0-9]*)\/([1-9][0-9]*)\z/, spec) do
      [_, i, k] ->
        {i, k} = {String.to_integer(i), String.to_integer(k)}

        cond do
          k != count ->
            {:error, "#{part} shard count mismatch: plan K=#{k}, #{count_source} K=#{count}"}

          i > count ->
            {:error, "#{part} shard #{i} is outside 1..#{count}"}

          true ->
            members = Enum.at(shards, i - 1)

            {:ok,
             %{
               directory_key => members,
               mode: :part,
               part: part,
               shard: i,
               count: count,
               digest: shard_digest(members)
             }}
        end

      nil ->
        {:error, "malformed --shard #{inspect(spec)}: expected I/K with positive integers"}
    end
  end

  @doc """
  ELZ-542: the aggregate shards, a list of sorted ID lists, from the ready IDs sorted by ID and the constants of
  `test/support/aggregate_shards.json`: first one shard for each `heavy` ID, in list order; then the other ready
  IDs dealt round-robin over `ceil(count / shard_size)` shards (the ID at sorted index `i` goes to shard `i rem n`).
  A `heavy` ID that is not ready, a duplicate `heavy` entry and a `shard_size` that is not a positive integer raise.
  scripts/aggregate-shards.py applies the same rule; test/check_selection_test.exs compares the two.
  """
  def aggregate_shards(registry, constants \\ aggregate_constants()) do
    aggregate =
      case constants do
        %{"root_shard_size" => _, "root_heavy" => _} when map_size(constants) == 4 ->
          Map.drop(constants, ["root_shard_size", "root_heavy"])

        _ ->
          constants
      end

    shard_partition(ready_ids(registry), aggregate)
  end

  def aggregate_constants(root \\ File.cwd!()) do
    root |> Path.join(@aggregate_shards_file) |> File.read!() |> Jason.decode!()
  end

  @doc "Root-a Piece directories, partitioned with the same rule as the aggregate IDs."
  def root_a_shards(root \\ File.cwd!()) do
    %{"root_shard_size" => size, "root_heavy" => heavy} = aggregate_constants(root)

    ids =
      root
      |> root_a_files()
      |> Enum.map(&piece_id_from_test/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    for shard <- piece_shards(ids, size, heavy) do
      Enum.map(shard, &"pieces/#{&1}")
    end
  end

  defp root_a_files(root) do
    for directory <- ["test", "pieces"],
        path <- Path.wildcard(Path.join([root, directory, "**/*_test.exs"])),
        File.regular?(path),
        relative = Path.relative_to(path, root),
        relative not in @root_b_tests,
        "examples" not in Path.split(relative),
        not String.ends_with?(relative, "test_helper.exs"),
        do: relative
  end

  defp piece_id_from_test(path) do
    case Path.split(path) do
      ["pieces", family, piece, _ | _] -> family <> "/" <> piece
      _ -> nil
    end
  end

  def shard_partition(ready, %{"shard_size" => size, "heavy" => heavy} = constants)
      when map_size(constants) == 2,
      do: piece_shards(ready, size, heavy)

  def shard_partition(_ready, constants),
    do:
      raise(
        ArgumentError,
        "the constants must hold exactly shard_size and heavy: #{inspect(constants)}"
      )

  @doc "Deal sorted IDs over the requested shards, with each heavy ID alone in list order."
  def piece_shards(ready, size, heavy) do
    unless is_integer(size) and size > 0,
      do: raise(ArgumentError, "shard_size must be a positive integer, not #{inspect(size)}")

    unless is_list(heavy) and Enum.all?(heavy, &is_binary/1),
      do: raise(ArgumentError, "heavy must be a list of IDs")

    case heavy -- Enum.uniq(heavy) do
      [] ->
        :ok

      duplicates ->
        raise ArgumentError, "duplicate heavy entry: #{Enum.join(Enum.uniq(duplicates), ", ")}"
    end

    ready = Enum.sort(ready)

    case Enum.reject(heavy, &(&1 in ready)) do
      [] -> :ok
      missing -> raise ArgumentError, "heavy ID that is not ready: #{Enum.join(missing, ", ")}"
    end

    rest = ready -- heavy
    n = div(length(rest) + size - 1, size)

    dealt =
      for j <- 0..(n - 1)//1 do
        rest
        |> Enum.with_index()
        |> Enum.filter(fn {_id, i} -> rem(i, n) == j end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()
      end

    Enum.map(heavy, &[&1]) ++ dealt
  end

  @doc "ELZ-542: the SHA-256 (lower-case hex) of the sorted IDs joined by newlines, as in the shard's marker."
  def shard_digest(ids) do
    :crypto.hash(:sha256, Enum.join(Enum.sort(ids), "\n")) |> Base.encode16(case: :lower)
  end

  def full(registry) do
    plan(registry, :full, ready_ids(registry), @consumer_ids, "full check (default)")
  end

  @doc "Select from a validated Registry and a complete changed-path result."
  def for_changes(registry, {:error, reason}), do: fallback(registry, reason)
  def for_changes(registry, {:ok, []}), do: fallback(registry, "empty changed-path set")

  def for_changes(registry, {:ok, paths}) when is_list(paths) do
    owners = Map.new(ready_ids(registry), &{"pieces/#{&1}", &1})

    mapped =
      Enum.map(paths, fn path ->
        with true <- safe_path?(path),
             ["pieces", family, name | [_ | _]] <- String.split(path, "/"),
             id when is_binary(id) <- owners["pieces/#{family}/#{name}"] do
          {:ok, id}
        else
          _ -> {:unknown, path}
        end
      end)

    # ELZ-463: every changed ready ID outside the inventory runs once in a copied consumer of its own, also
    # when a shared path makes the run select everything.
    own = own_consumers(for {:ok, id} <- mapped, do: id)

    case Enum.find(mapped, &match?({:unknown, _}, &1)) do
      {:unknown, path} ->
        fallback(registry, "shared or unmapped path: #{inspect(path)}")
        |> Map.put(:new_piece_consumers, own)

      nil ->
        changed = MapSet.new(mapped, fn {:ok, id} -> id end)
        affected = dependants(registry, changed)
        selected = Enum.filter(@consumer_ids, &MapSet.member?(affected, &1))

        plan(registry, :affected, Enum.sort(affected), selected, "changed Pieces and dependants")
        |> Map.put(:new_piece_consumers, own)
    end
  end

  def for_changes(registry, _), do: fallback(registry, "malformed changed-path input")

  def from_git(registry, base, root \\ File.cwd!()) do
    case changed_paths(root, base) do
      {:ok, diff} ->
        git_selection(registry, diff, root)

      {:error, reason} ->
        fallback(registry, reason)
        |> Map.put(:comparison, "unavailable (requested #{inspect(base)})")
    end
  end

  @doc """
  The selection whose own consumers a full-suite pull request runs (scripts/check-changed-piece-consumers.exs):
  `from_git/3`, with the prose-only filter, or `{:error, reason}` when the Git comparison is unavailable (the
  script then refuses; it never runs an empty or a narrower set because the comparison failed).
  """
  def changed_piece_consumers(registry, base, root \\ File.cwd!()) do
    with {:ok, diff} <- changed_paths(root, base), do: {:ok, git_selection(registry, diff, root)}
  end

  defp git_selection(registry, %{paths: paths, base: resolved, head: head}, root) do
    registry
    |> for_changes({:ok, paths})
    |> Map.put(:comparison, "#{resolved} -> #{head} + working tree/untracked files")
    |> skip_prose_only(root, resolved)
  end

  # Only the own consumers (`new_piece_consumers`) of a Git-backed selection are reduced: Piece tests, per-ID
  # consumers of the inventory and the aggregate are never reduced here, and a selection without a base keeps all.
  defp skip_prose_only(%{new_piece_consumers: [_ | _] = own} = selection, root, base) do
    {skipped, kept} = Enum.split_with(own, &prose_only_piece?(root, base, &1))

    selection
    |> Map.put(:new_piece_consumers, kept)
    |> Map.put(:prose_only_skipped, skipped)
  end

  defp skip_prose_only(selection, _root, _base), do: selection

  @doc """
  Whether the change of ready Piece `id` since `base` (commits, working tree and untracked files) is prose only:
  the Piece's own contribution to its copied consumer (its copied files, its part of `mix.exs` and of the
  configuration, its declared dependencies) is byte-identical to the base. A changed dependency or shared file is
  not part of this answer; a changed dependency keeps its own consumer by its own change, and full-suite pull
  requests and `main` run the aggregate.

  True only when all of these hold:

  - every changed path below `pieces/<id>/` is a modified regular README or `piece.json` (no untracked path
    there; no addition, deletion, rename, symlink or mode change);
  - the `piece.json` of the base and of the working tree both decode to JSON objects with `"status": "ready"`
    that are strictly equal (`===`, so 1 and 1.0 differ) without the prose fields contract, limits, grounding
    and operations;
  - `registry/catalogue.json` of the base and of the working tree (a regular file) each hold exactly one row for
    `id`, with `"status": "ready"` and the manifest `pieces/<id>/piece.json`, and the two rows are strictly
    equal. So a first promotion to ready, or a catalogue row that adds or changes a key, runs the consumer.

  Any Git error, a missing or malformed manifest or catalogue, or any other difference gives false: the consumer
  runs.
  """
  def prose_only_piece?(root, base, id)
      when is_binary(root) and is_binary(base) and base != "" and is_binary(id) do
    dir = "pieces/#{id}/"
    manifest = dir <> "piece.json"

    with true <- Regex.match?(~r/\A[a-z0-9][a-z0-9-]*\/[a-z0-9][a-z0-9-]*\z/, id),
         {:ok, resolved} <- commit(root, base),
         {:ok, raw} <-
           git(root, [
             "diff",
             "--no-ext-diff",
             "--no-renames",
             "--raw",
             "-z",
             "--no-abbrev",
             "--ignore-submodules=none",
             "--no-relative",
             resolved,
             "--",
             dir
           ]),
         {:ok, untracked} <-
           git(root, ["ls-files", "--others", "--exclude-standard", "-z", "--", dir]),
         {:ok, []} <- nul_paths(untracked),
         {:ok, [_ | _] = changed} <- prose_modifications(raw, Enum.map(@prose_files, &(dir <> &1))),
         true <- Enum.all?(changed, &(regular(Path.join(root, &1)) == :ok)),
         {:ok, old} <- git(root, ["cat-file", "blob", "#{resolved}:#{manifest}"]),
         {:ok, %{"status" => "ready"} = old} <- Jason.decode(old),
         :ok <- regular(Path.join(root, manifest)),
         {:ok, new} <- File.read(Path.join(root, manifest)),
         {:ok, %{"status" => "ready"} = new} <- Jason.decode(new),
         {:ok, old_index} <- git(root, ["cat-file", "blob", "#{resolved}:#{@catalogue}"]),
         {:ok, old_row} <- catalogue_row(old_index, id, manifest),
         :ok <- regular(Path.join(root, @catalogue)),
         {:ok, new_index} <- File.read(Path.join(root, @catalogue)),
         {:ok, new_row} <- catalogue_row(new_index, id, manifest) do
      old_row === new_row and Map.drop(old, @prose_fields) === Map.drop(new, @prose_fields)
    else
      _ -> false
    end
  end

  def prose_only_piece?(_root, _base, _id), do: false

  # The paths of the raw diff, when each one is an in-place modification of an allowed regular file.
  defp prose_modifications("", _allowed), do: {:ok, []}

  defp prose_modifications(raw, allowed) do
    entries = String.split(raw, "\0")

    if List.last(entries) == "" and rem(length(entries) - 1, 2) == 0 do
      entries
      |> Enum.drop(-1)
      |> Enum.chunk_every(2)
      |> Enum.reduce_while({:ok, []}, fn [header, path], {:ok, acc} ->
        case Regex.run(~r/\A:([0-7]{6}) ([0-7]{6}) [0-9a-f]{40} [0-9a-f]{40} M\z/, header) do
          [_, mode, mode] when mode in ["100644", "100755"] ->
            if path in allowed, do: {:cont, {:ok, [path | acc]}}, else: {:halt, :error}

          _ ->
            {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  # The one catalogue row of `id`, when it is ready and names `manifest`; anything else is :error.
  defp catalogue_row(bytes, id, manifest) do
    with {:ok, %{"entries" => entries}} when is_list(entries) <- Jason.decode(bytes),
         [%{"status" => "ready", "manifest" => ^manifest} = row] <-
           Enum.filter(entries, &match?(%{"id" => ^id}, &1)) do
      {:ok, row}
    else
      _ -> :error
    end
  end

  defp regular(file) do
    case File.lstat(file) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      _ -> :error
    end
  end

  @doc "One line for each own consumer that a Git-backed selection skipped, naming the Piece and the reason."
  def prose_only_lines(selection) do
    for id <- Map.get(selection, :prose_only_skipped, []) do
      "ELZOO OWN CONSUMER SKIPPED: #{id} (prose-only: since the base only the README and the " <>
        "contract, limits, grounding and operations of piece.json changed; its Piece tests still run)"
    end
  end

  defp prose_only_report(selection) do
    case prose_only_lines(selection) do
      [] -> nil
      lines -> Enum.join(lines, "\n")
    end
  end

  @doc "Read tracked changes and untracked files, preserving both sides of renames."
  def changed_paths(root, base) when is_binary(base) and base != "" do
    with {:ok, resolved} <- commit(root, base),
         {:ok, head} <- commit(root, "HEAD"),
         {:ok, tracked} <-
           git(root, [
             "diff",
             "--no-ext-diff",
             "--no-renames",
             "--ignore-submodules=none",
             "--no-relative",
             "--name-only",
             "-z",
             resolved,
             "--"
           ]),
         {:ok, untracked} <- git(root, ["ls-files", "--others", "--exclude-standard", "-z"]),
         {:ok, paths} <- nul_paths(tracked),
         {:ok, extra} <- nul_paths(untracked) do
      {:ok, %{base: resolved, head: head, paths: Enum.sort(Enum.uniq(paths ++ extra))}}
    end
  end

  def changed_paths(_, _), do: {:error, "missing comparison base"}

  @doc """
  Small gate, first half (no Registry needed): the changed paths since `base` (commits, working tree and untracked
  files, as in affected mode) must all be in the Piece-only class of scripts/ci-change-class.py, the single allowlist
  shared with the CI workflow. Returns `{:ok, %{pieces: ids, comparison: text}}` or `{:error, reason}`: the mode
  refuses, it never falls back to a narrower or a wider run.
  """
  def piece_changes(base, root \\ File.cwd!(), classify \\ &classify_piece_paths/1) do
    with {:ok, %{paths: paths, base: resolved, head: head}} <- changed_paths(root, base),
         :ok <- nonempty(paths),
         :ok <- no_special_modes(root, resolved),
         :ok <- no_special_entries(root, paths),
         {:ok, ids} <- classify.(paths),
         :ok <- catalogue_matches_pieces(root, resolved, paths, ids) do
      {:ok,
       %{
         pieces: ids,
         base: resolved,
         comparison: "#{resolved} -> #{head} + working tree/untracked files"
       }}
    end
  end

  @doc """
  Small gate, second half: the tests of each changed Piece, of each ready Piece that depends on a changed one
  (transitively, the closure of affected mode), all ordinary root tests in `test/` and the per-ID consumers of
  the affected ready IDs. The aggregate consumer never runs here. A changed directory that is not a ready ID (a new
  Piece) has no dependants and no consumer; its own tests run. Each changed ready ID outside the inventory, whether
  or not it was ready at the base, gets a copied consumer of its own, in which only its own tests run
  (`new_piece_consumers`, ELZ-153, ELZ-463); a dependant gets none. When `changes` holds the Git `base` (as
  `piece_changes/3` returns it), an own consumer whose change is prose only (`prose_only_piece?/3`) is skipped
  and listed in `prose_only_skipped`; its Piece tests still run.
  """
  def piece(registry, %{pieces: [_ | _] = ids} = changes, root \\ File.cwd!()) do
    ready = ready_ids(registry)
    changed_ready = Enum.filter(ids, &(&1 in ready))

    affected =
      if changed_ready == [],
        do: [],
        else: Enum.sort(dependants(registry, MapSet.new(changed_ready)))

    selected = Enum.filter(@consumer_ids, &(&1 in affected))

    piece_tests =
      (ids ++ affected)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(&"pieces/#{&1}/test")
      |> Enum.filter(&File.dir?(Path.join(root, &1)))

    selection = %{
      mode: :piece,
      comparison: Map.get(changes, :comparison, "not requested"),
      changed: Enum.sort(ids),
      new: Enum.sort(ids -- ready),
      affected: affected,
      selected: Enum.sort(selected),
      skipped: Enum.sort(@consumer_ids -- selected),
      new_piece_consumers: own_consumers(changed_ready),
      prose_only_skipped: [],
      test_paths: piece_tests ++ @piece_root_tests
    }

    case changes do
      %{base: base} when is_binary(base) -> skip_prose_only(selection, root, base)
      _ -> selection
    end
  end

  # The changed ready IDs (ready at the head) that have no per-ID consumer in the inventory.
  defp own_consumers(changed_ready),
    do: changed_ready |> Enum.uniq() |> Enum.reject(&(&1 in @consumer_ids)) |> Enum.sort()

  defp nonempty([]), do: {:error, "empty changed-path set"}
  defp nonempty(_), do: :ok

  defp catalogue_matches_pieces(root, base, paths, ids) do
    if "registry/catalogue.json" in paths do
      with {:ok, base_bytes} <- git(root, ["show", "#{base}:registry/catalogue.json"]),
           {:ok, head_bytes} <- File.read(Path.join(root, "registry/catalogue.json")),
           {:ok, %{"entries" => old_entries} = base_cat} when is_list(old_entries) <-
             Jason.decode(base_bytes),
           {:ok, %{"entries" => new_entries} = head_cat} when is_list(new_entries) <-
             Jason.decode(head_bytes),
           true <- Map.delete(base_cat, "entries") === Map.delete(head_cat, "entries"),
           {:ok, old_map} <- index_catalogue_entries(old_entries),
           {:ok, new_map} <- index_catalogue_entries(new_entries) do
        all_ids = MapSet.union(MapSet.new(Map.keys(old_map)), MapSet.new(Map.keys(new_map)))

        extra =
          all_ids
          |> Enum.filter(&(Map.get(old_map, &1) !== Map.get(new_map, &1)))
          |> Enum.reject(&(&1 in ids))
          |> Enum.sort()

        if extra == [],
          do: :ok,
          else:
            {:error,
             "registry/catalogue.json changed outside changed pieces: #{Enum.join(extra, ", ")}"}
      else
        _ -> {:error, "registry/catalogue.json change could not be verified as Piece-only"}
      end
    else
      :ok
    end
  end

  defp index_catalogue_entries(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn
      %{"id" => id} = entry, {:ok, acc} when is_binary(id) ->
        if Map.has_key?(acc, id),
          do: {:halt, :error},
          else: {:cont, {:ok, Map.put(acc, id, entry)}}

      _, _ ->
        {:halt, :error}
    end)
  end

  # Removed or replaced special entries are invisible to lstat. Keep the base-to-working-tree comparison.
  defp no_special_modes(root, base) do
    with {:ok, output} <-
           git(root, [
             "diff",
             "--no-ext-diff",
             "--no-renames",
             "--raw",
             "-z",
             "--no-abbrev",
             "--ignore-submodules=none",
             "--no-relative",
             base,
             "--"
           ]),
         true <- output == "" or String.ends_with?(output, "\0") do
      output
      |> String.split("\0")
      |> Enum.drop(-1)
      |> Enum.chunk_every(2)
      |> Enum.reduce_while(:ok, fn
        [header, path], :ok ->
          case {Regex.run(~r/\A:([0-7]{6}) ([0-7]{6}) [0-9a-f]{40} [0-9a-f]{40} [ADMT]\z/, header),
                safe_path?(path)} do
            {[_, old, new], true} when old in ["120000", "160000"] or new in ["120000", "160000"] ->
              {:halt, {:error, "tracked symlink or submodule in the change: #{inspect(path)}"}}

            {[_, old, new], true}
            when old in ["000000", "100644", "100755"] and new in ["000000", "100644", "100755"] and
                   (old != "000000" or new != "000000") ->
              {:cont, :ok}

            _ ->
              {:halt, {:error, "malformed Git mode output"}}
          end

        _, :ok ->
          {:halt, {:error, "malformed Git mode output"}}
      end)
    else
      false -> {:error, "malformed Git mode output"}
      error -> error
    end
  end

  # The Git name list has no file modes: a symlink or a directory (a submodule checkout) in the working tree refuses.
  defp no_special_entries(root, paths) do
    case Enum.find(paths, &(special_entry(Path.join(root, &1)) != nil)) do
      nil -> :ok
      path -> {:error, "#{special_entry(Path.join(root, path))} in the change: #{inspect(path)}"}
    end
  end

  defp special_entry(file) do
    case File.lstat(file) do
      {:ok, %File.Stat{type: :symlink}} -> "symlink"
      {:ok, %File.Stat{type: :directory}} -> "directory or submodule"
      {:ok, %File.Stat{type: :regular}} -> nil
      {:ok, %File.Stat{type: type}} -> "#{type} entry"
      {:error, :enoent} -> nil
      {:error, reason} -> "unreadable path (#{reason})"
    end
  end

  @doc "The Piece-only rule of scripts/ci-change-class.py (`piece-paths`), applied to a path list."
  def classify_piece_paths(paths, script \\ Path.expand("scripts/ci-change-class.py")) do
    case System.cmd("python3", [script, "piece-paths" | paths], stderr_to_stdout: true) do
      {output, 0} -> piece_verdict(Jason.decode(output))
      {_, status} -> {:error, "the Piece-only classifier failed (exit #{status})"}
    end
  rescue
    error in ErlangError -> {:error, "python3 unavailable: #{inspect(error.original)}"}
  end

  defp piece_verdict({:ok, %{"piece_only" => true, "pieces" => [_ | _] = ids, "refused" => nil}}) do
    if Enum.all?(
         ids,
         &(is_binary(&1) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]*\/[a-z0-9][a-z0-9-]*\z/, &1))
       ),
       do: {:ok, Enum.sort(ids)},
       else: {:error, "malformed Piece IDs from the classifier"}
  end

  defp piece_verdict({:ok, %{"piece_only" => false, "refused" => path}}) when is_binary(path),
    do: {:error, "path outside the Piece-only class: #{inspect(path)}"}

  defp piece_verdict({:ok, %{"piece_only" => false, "refused" => nil}}),
    do: {:error, "no changed path below pieces/<family>/<name>/"}

  defp piece_verdict(_), do: {:error, "malformed answer of the Piece-only classifier"}

  @doc """
  The guard stages that run before the test stage, as `{stage name, command, arguments}`. Only the small gate has
  one: the hosted job `check-plan` runs scripts/test-ci-change-class.py for every pull request, and a Piece task
  would see its failure only after a push. The full check, the affected check and the parts run no guard here (the
  plan job runs it for them).
  """
  def guards(%{mode: :piece}),
    do: [{"classifier_guard", "python3", ["scripts/test-ci-change-class.py"]}]

  def guards(_selection), do: []

  def test_args(%{mode: :full}), do: ["--warnings-as-errors"]

  # An include wins over the default exclusion of test/test_helper.exs, for the named IDs only.
  def test_args(%{mode: :piece, skipped: skipped, new_piece_consumers: own, test_paths: paths}) do
    ["--warnings-as-errors"] ++
      Enum.flat_map(@aggregate_tags, &["--exclude", &1]) ++
      Enum.flat_map(skipped, &["--exclude", "consumer_id:#{&1}"]) ++
      Enum.flat_map(own, &["--include", "new_piece_consumer:#{&1}"]) ++ paths
  end

  def test_args(%{mode: :affected, skipped: skipped, aggregate: aggregate} = selection) do
    ["--warnings-as-errors"] ++
      if(aggregate, do: [], else: Enum.flat_map(@aggregate_tags, &["--exclude", &1])) ++
      Enum.flat_map(skipped, &["--exclude", "consumer_id:#{&1}"]) ++
      Enum.flat_map(
        Map.get(selection, :new_piece_consumers, []),
        &["--include", "new_piece_consumer:#{&1}"]
      )
  end

  def test_args(%{mode: :part, part: "aggregate", shard: shard}) do
    %{include: include, exclude: []} = part_filters("aggregate", shard)
    ["--warnings-as-errors"] ++ Enum.flat_map(include, &["--only", &1])
  end

  def test_args(%{mode: :part, part: "root-a", shard: shard, dirs: dirs, root: root}) do
    outside_shard =
      Enum.reject(root_a_files(root), fn path ->
        case piece_id_from_test(path) do
          nil -> shard == 1
          id -> "pieces/#{id}" in dirs
        end
      end)

    exclusions =
      ["consumer_id" | @aggregate_tags] ++
        Enum.map(@root_b_tests ++ outside_shard, &"file:#{Path.expand(&1, root)}")

    ["--warnings-as-errors", "--slowest-modules", "20"] ++
      Enum.flat_map(exclusions, &["--exclude", &1])
  end

  def test_args(%{mode: :part, part: part}) do
    %{include: include, exclude: exclude} = part_filters(part)

    ["--warnings-as-errors"] ++
      Enum.flat_map(include, &["--only", &1]) ++ Enum.flat_map(exclude, &["--exclude", &1])
  end

  @doc """
  ELZ-603: validate the actual arguments before the small gate runs Mix.test. The guard lives outside
  the selected suite, so omitting the root path (or excluding the coverage tests) cannot hide its failure.
  Mix discovers the entire root test directory with its normal configuration; the only allowed filters
  are the existing consumer-unit filters, which cannot exclude an ordinary root test.
  """
  def validate_piece_test_args!(selection, args, root \\ File.cwd!()) do
    {opts, paths, invalid} =
      OptionParser.parse(args,
        strict: [warnings_as_errors: :boolean, exclude: :keep, include: :keep]
      )

    expected_excludes = @aggregate_tags ++ Enum.map(selection.skipped, &"consumer_id:#{&1}")
    expected_includes = Enum.map(selection.new_piece_consumers, &"new_piece_consumer:#{&1}")

    unless invalid == [] and Keyword.get_values(opts, :warnings_as_errors) == [true] and
             Enum.sort(Keyword.get_values(opts, :exclude)) == Enum.sort(expected_excludes) and
             Enum.sort(Keyword.get_values(opts, :include)) == Enum.sort(expected_includes) and
             Enum.count(paths, &(&1 == "test")) == 1 and
             Enum.all?(
               paths,
               &(&1 == "test" or
                   Regex.match?(~r/\Apieces\/[a-z0-9][a-z0-9-]*\/[a-z0-9][a-z0-9-]*\/test\z/, &1))
             ) and
             File.dir?(Path.join(root, "test")) do
      Mix.raise(
        "Piece root coverage is incomplete: expected the entire test/ directory and only consumer filters; run mix check"
      )
    end

    :ok
  end

  @doc """
  The ExUnit filters of one part, as `mix test` takes them (`--only` and `--exclude`). The single source
  of the part's test arguments and of the partition check in test/export_test.exs.

  Notes on ExUnit: `--exclude consumer_id` drops every test that has that tag, whatever its value; an
  `--only` filter wins over an `--exclude` filter, so the database-free consumers are listed one by one
  (every per-ID consumer except the PostgreSQL ones). Root parts load all files and exclude the other
  group's files by absolute name. The partition test checks every loaded test identity.
  """
  def part_filters("root-a"),
    do: %{
      include: [],
      exclude:
        ["consumer_id" | @aggregate_tags] ++ Enum.map(@root_b_tests, &"file:#{Path.expand(&1)}")
    }

  def part_filters("root-b") do
    files = Path.wildcard("test/**/*.exs") ++ Path.wildcard("pieces/**/*.exs")

    %{
      include: [],
      exclude:
        ["consumer_id" | @aggregate_tags] ++
          Enum.map(files -- @root_b_tests, &"file:#{Path.expand(&1)}")
    }
  end

  # ELZ-542: the aggregate part as a whole is every shard test and the whole-catalogue test; `mix check` runs it one
  # shard at a time (`part_filters/2`), and shard 1 also runs the whole-catalogue test.
  def part_filters("aggregate"), do: %{include: @aggregate_tags, exclude: []}

  def part_filters("consumers-db"),
    do: %{
      include: Enum.map(@postgres_consumer_ids, &"consumer_id:#{&1}"),
      exclude: []
    }

  def part_filters("consumers"),
    do: %{
      include: Enum.map(@consumer_ids -- @postgres_consumer_ids, &"consumer_id:#{&1}"),
      exclude: []
    }

  def part_filters("aggregate", shard) when is_integer(shard) and shard > 0,
    do: %{
      include: ["aggregate_shard:#{shard}"] ++ if(shard == 1, do: ["aggregate_whole"], else: []),
      exclude: []
    }

  def report(%{mode: :part, part: "root-a", shard: shard, count: count, dirs: dirs}) do
    "ELZOO CHECK SELECTION: part root-a, shard #{shard}/#{count}\n" <>
      "Piece directories (#{length(dirs)}): #{inspect(dirs, limit: :infinity)}\n" <>
      "LIMIT: only this shard's file tests run together in the root project."
  end

  def report(%{mode: :part, part: "aggregate", shard: shard, count: count, ids: ids}) do
    "ELZOO CHECK SELECTION: part aggregate, shard #{shard}/#{count}\n" <>
      "Shard IDs (#{length(ids)}): #{inspect(ids, limit: :infinity)}\n" <>
      if(shard == 1,
        do: "Whole-catalogue test: selected (every ready ID compiled and started together)\n",
        else: ""
      ) <>
      "LIMIT: one shard of the aggregate part (#{count} shards; the whole-catalogue test runs in shard 1); " <>
      "the full check is the five parts #{Enum.join(@parts, ", ")} together."
  end

  def report(%{mode: :part, part: part}) do
    "ELZOO CHECK SELECTION: part #{part}\n" <>
      "LIMIT: one of the parts #{Enum.join(@parts, ", ")}; the full check is the five together."
  end

  def report(%{mode: :piece} = selection) do
    [
      "ELZOO CHECK SELECTION: piece (small gate)",
      "Comparison: #{selection.comparison}",
      "Changed Piece IDs: #{inspect(selection.changed, limit: :infinity)}",
      "Changed Piece directories that are not ready IDs: #{inspect(selection.new, limit: :infinity)}",
      "Affected ready IDs (changed and dependants): #{inspect(selection.affected, limit: :infinity)}",
      "Selected consumer IDs (#{length(selection.selected)}): #{inspect(selection.selected, limit: :infinity)}",
      "Skipped consumer IDs (#{length(selection.skipped)}): #{inspect(selection.skipped, limit: :infinity)}",
      "Changed ready IDs without a per-ID consumer, each run in a copied consumer of its own with its own tests " <>
        "only (#{length(selection.new_piece_consumers)}): #{inspect(selection.new_piece_consumers, limit: :infinity)}",
      prose_only_report(selection),
      "Test paths: #{inspect(selection.test_paths, limit: :infinity)}",
      "Root inputs: all Pieces; every ordinary test in test/ is selected",
      "Aggregate shards and whole-catalogue test: not run in piece mode",
      "Ash spike: not run in piece mode",
      "Guard before the tests: " <>
        Enum.map_join(guards(selection), "; ", fn {name, command, args} ->
          "#{name} (#{Enum.join([command | args], " ")})"
        end),
      "LIMIT: a selected check, not the full check: only the test paths above run (unselected per-ID consumers " <>
        "excluded; the own consumer of a changed Piece runs the tests of that Piece only, and a dependant gets " <>
        "none); the aggregate shards and the Ash spike do not run. The full check runs " <>
        "on main after the merge."
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  def report(selection) do
    [
      "ELZOO CHECK SELECTION: #{selection.mode}",
      "Comparison: #{Map.get(selection, :comparison, "not requested")}",
      "Reason: #{selection.reason}",
      "Affected ready IDs: #{inspect(selection.affected, limit: :infinity)}",
      "Selected consumer IDs (#{length(selection.selected)}): #{inspect(selection.selected, limit: :infinity)}",
      "Skipped consumer IDs (#{length(selection.skipped)}): #{inspect(selection.skipped, limit: :infinity)}",
      "Ready IDs without a fixed per-ID consumer: #{inspect(selection.without_consumer, limit: :infinity)}",
      "Affected ready IDs outside selected consumer closures: #{inspect(selection.uncovered, limit: :infinity)}",
      if(selection.mode == :affected,
        do:
          "Changed ready IDs without a per-ID consumer, each run in a copied consumer of its own: " <>
            inspect(Map.get(selection, :new_piece_consumers, []), limit: :infinity)
      ),
      prose_only_report(selection),
      "Aggregate shards and whole-catalogue test: #{if selection.aggregate, do: "selected (all ready IDs)", else: "skipped"}; #{selection.aggregate_reason}",
      "OTP-only consumer and all root tests: selected",
      if(selection.mode == :affected,
        do:
          "LIMIT: unselected consumer checks are not validated; main's full check remains required.",
        else: "Full consumer coverage requested."
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  def success_marker(%{mode: :full}), do: "ELZOO CHECK PASSED"

  def success_marker(%{mode: :part, part: "root-a", shard: shard, count: count, digest: digest}),
    do: "ELZOO ROOT A SHARD PASSED #{shard}/#{count} dirs=#{digest}"

  def success_marker(%{mode: :part, part: "root-b"}), do: "ELZOO ROOT B SUITE PASSED"

  def success_marker(%{mode: :part, part: "aggregate", shard: shard, count: count, digest: digest}),
    do: "ELZOO AGGREGATE SHARD PASSED #{shard}/#{count} ids=#{digest}"

  def success_marker(%{mode: :part, part: "consumers-db"}), do: "ELZOO CONSUMERS DB PASSED"
  def success_marker(%{mode: :part, part: "consumers"}), do: "ELZOO CONSUMERS PASSED"

  def success_marker(%{mode: :piece}),
    do: "ELZOO PIECE CHECK PASSED (all ordinary roots; selected, not full; see LIMIT)"

  def success_marker(%{mode: :affected}),
    do: "ELZOO AFFECTED CHECK PASSED (not full consumer acceptance; see selected consumer scope)"

  defp fallback(registry, reason) do
    plan(registry, :affected, ready_ids(registry), @consumer_ids, "select all: #{reason}")
    |> Map.put(:aggregate, true)
    |> Map.put(:aggregate_reason, "full fallback: #{reason}")
  end

  defp plan(registry, mode, affected, selected, reason) do
    # Use the same closure as Export.plan!, including dependencies of consumers
    # that have no standalone test of their own. Never trade their copying
    # evidence for a shorter PR: uncovered affected IDs need the aggregate.
    covered =
      if selected == [],
        do: [],
        else: registry |> Elzoo.Registry.select!(selected) |> Enum.map(& &1["id"])

    uncovered = Enum.sort(affected -- covered)

    %{
      mode: mode,
      reason: reason,
      affected: Enum.sort(affected),
      selected: Enum.sort(selected),
      skipped: Enum.sort(@consumer_ids -- selected),
      without_consumer: ready_ids(registry) -- @consumer_ids,
      uncovered: uncovered,
      aggregate: mode == :full or uncovered != [],
      aggregate_reason:
        cond do
          mode == :full -> "full check (default)"
          uncovered != [] -> "affected IDs lack copying coverage in selected per-ID consumers"
          true -> "every affected ready ID is covered by selected per-ID consumers"
        end
    }
  end

  defp ready_ids(registry) do
    registry.entries
    |> Map.values()
    |> Enum.filter(&(&1["status"] == "ready"))
    |> Enum.map(& &1["id"])
    |> Enum.sort()
  end

  defp dependants(registry, affected) do
    next =
      Enum.reduce(ready_ids(registry), affected, fn id, acc ->
        if Enum.any?(registry.entries[id]["dependencies"], &MapSet.member?(affected, &1)),
          do: MapSet.put(acc, id),
          else: acc
      end)

    if MapSet.equal?(affected, next), do: next, else: dependants(registry, next)
  end

  defp safe_path?(path) when is_binary(path) do
    String.valid?(path) and Path.type(path) == :relative and
      not String.contains?(path, ["\\", "\0", "\n", "\r"]) and
      Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."]))
  end

  defp safe_path?(_), do: false

  defp commit(root, ref) do
    with {:ok, output} <-
           git(root, ["rev-parse", "--verify", "--end-of-options", "#{ref}^{commit}"]) do
      sha = String.trim(output)

      if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
        do: {:ok, sha},
        else: {:error, "invalid comparison commit"}
    end
  end

  defp git(root, args) do
    case System.cmd("git", args,
           cd: root,
           stderr_to_stdout: true,
           env: [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}]
         ) do
      {output, 0} -> {:ok, output}
      {_, status} -> {:error, "git #{hd(args)} failed (exit #{status})"}
    end
  rescue
    error in ErlangError -> {:error, "git unavailable: #{inspect(error.original)}"}
  end

  defp nul_paths(""), do: {:ok, []}

  defp nul_paths(output) do
    paths = String.split(output, "\0")

    if List.last(paths) == "" and Enum.all?(Enum.drop(paths, -1), &safe_path?/1),
      do: {:ok, Enum.drop(paths, -1)},
      else: {:error, "malformed Git changed-path output"}
  end
end
