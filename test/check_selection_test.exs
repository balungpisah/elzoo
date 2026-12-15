defmodule Elzoo.CheckSelectionTest do
  use ExUnit.Case, async: true
  alias Elzoo.CheckSelection, as: Selection

  # ELZ-542: the tags of the aggregate part, the shard tests and the whole-catalogue test.
  @aggregate_tags [%{aggregate_shard: 1}, %{aggregate_shard: 4}, %{aggregate_whole: true}]

  setup do
    entries =
      Map.new(Selection.consumer_ids() ++ ["runtime/unit", "workflow/approval"], fn id ->
        {id, %{"id" => id, "status" => "ready", "dependencies" => []}}
      end)
      |> put_in(["runtime/host", "dependencies"], ["runtime/unit"])
      |> put_in(["assembly/ingest-json-unit", "dependencies"], ["runtime/host"])

    %{registry: %{entries: entries}}
  end

  test "a Piece change selects its existing independent consumer", %{registry: registry} do
    selection = select(registry, ["pieces/delivery/transformation/lib/transform.ex"])
    assert selection.selected == ["delivery/transformation"]
    assert selection.affected == ["delivery/transformation"]
    assert length(selection.skipped) == 27
    refute selection.aggregate
    assert selection.uncovered == []
    assert_partition(selection)
  end

  test "dependency changes select transitive dependants through IDs without a consumer", ctx do
    selection = select(ctx.registry, ["pieces/runtime/unit/lib/unit.ex"])
    assert selection.selected == ["assembly/ingest-json-unit", "runtime/host"]
    assert selection.affected == ["assembly/ingest-json-unit", "runtime/host", "runtime/unit"]
    assert "runtime/unit" in selection.without_consumer
    refute selection.aggregate
    assert selection.uncovered == []
    assert_partition(selection)
  end

  # ELZ-463 (#1302): own consumers whose limits add up to more than the cap get the over-budget line before any
  # test runs; the gate still runs them.
  test "own consumers over the budget get the over-budget line naming them, and still run" do
    import ExUnit.CaptureIO
    registry = Elzoo.Registry.load!()
    two = ["assembly/run-engine", "assembly/checked-command"]
    over = Selection.piece(registry, %{pieces: two}, File.cwd!())
    assert over.new_piece_consumers == ["assembly/checked-command", "assembly/run-engine"]
    args = Selection.test_args(over)
    for id <- two, do: assert("new_piece_consumer:#{id}" in args)

    line =
      "ELZOO OWN CONSUMERS OVER BUDGET: 5100 s > 3600 s ids=assembly/checked-command,assembly/run-engine"

    local = capture_io(fn -> Selection.announce(over, false) end)
    assert local =~ Selection.report(over)
    assert local =~ line
    refute local =~ "::warning::"

    hosted = capture_io(fn -> Selection.announce(over, true) end)
    assert hosted =~ "::warning::" <> line

    one = Selection.piece(registry, %{pieces: ["assembly/run-engine"]}, File.cwd!())
    assert one.new_piece_consumers == ["assembly/run-engine"]

    for hosted? <- [false, true],
        do: refute(capture_io(fn -> Selection.announce(one, hosted?) end) =~ "OVER BUDGET")

    assert Selection.own_consumer_limit("core/effect") == Selection.own_consumer_default_ms()

    # `mix check` prints the announcement before it runs any test: Mix.Tasks.Check.run/1 calls announce/1 on
    # its selection, before the test stage.
    source = Mix.Tasks.Check.module_info(:compile)[:source] |> List.to_string()
    {:ok, ast} = Code.string_to_quoted(File.read!(source))

    {_, calls} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, [:Elzoo, :CheckSelection]}, :announce]}, _,
         [{:selection, _, _}]} = node,
        acc ->
          {node, [:announce | acc]}

        node, acc ->
          {node, acc}
      end)

    assert calls == [:announce]
  end

  # ELZ-463: affected mode runs the own consumer of each changed ready ID outside the inventory, also when a
  # shared path selects everything; an inventory ID, an unknown directory and a dependant get none.
  test "affected mode includes the own consumer of each changed ready ID outside the inventory",
       ctx do
    selection =
      select(ctx.registry, ["pieces/runtime/unit/lib/unit.ex", "pieces/core/port/lib/port.ex"])

    assert selection.new_piece_consumers == ["runtime/unit"]
    assert "--include" in Selection.test_args(selection)
    assert "new_piece_consumer:runtime/unit" in Selection.test_args(selection)
    assert Selection.report(selection) =~ ~s(copied consumer of its own: ["runtime/unit"])

    shared = select(ctx.registry, ["mix.exs", "pieces/workflow/approval/lib/approval.ex"])
    assert shared.aggregate
    assert shared.new_piece_consumers == ["workflow/approval"]

    assert select(ctx.registry, ["pieces/core/port/lib/port.ex"]).new_piece_consumers == []
    assert select(ctx.registry, ["pieces/family/unknown/lib/x.ex"]).new_piece_consumers == []
    refute "--include" in Selection.test_args(Selection.full(ctx.registry))
  end

  test "manifest, README, new and deleted paths inside a known Piece select its dependants", ctx do
    for relative <- ["piece.json", "README.md", "test/new_test.exs", "lib/deleted.ex"] do
      selection = select(ctx.registry, ["pieces/runtime/host/" <> relative])
      assert selection.selected == ["assembly/ingest-json-unit", "runtime/host"]
    end
  end

  test "an affected Piece without consumer closure coverage retains the aggregate", ctx do
    selection = select(ctx.registry, ["pieces/workflow/approval/lib/approval.ex"])
    assert selection.selected == []
    assert selection.affected == ["workflow/approval"]
    assert "workflow/approval" in selection.without_consumer
    assert selection.aggregate
    assert selection.uncovered == ["workflow/approval"]
    assert selection.aggregate_reason =~ "lack copying coverage"

    assert Selection.report(selection) =~
             "Aggregate shards and whole-catalogue test: selected (all ready IDs)"

    assert Selection.report(selection) =~ "OTP-only consumer and all root tests: selected"
    assert Selection.report(selection) =~ "unselected consumer checks are not validated"

    for tags <- @aggregate_tags,
        do: assert(:ok == ExUnit.Filters.eval([], exclusion_filters(selection), tags, []))

    assert_partition(selection)
  end

  test "an uncovered transitive dependant also requires the aggregate", ctx do
    registry = put_in(ctx.registry, [:entries, "workflow/approval", "dependencies"], ["core/port"])
    selection = select(registry, ["pieces/core/port/README.md"])
    assert selection.selected == ["core/port"]
    assert selection.affected == ["core/port", "workflow/approval"]
    assert selection.uncovered == ["workflow/approval"]
    assert selection.aggregate
  end

  test "shared fallback keeps the aggregate even when all ready IDs have fixed consumers", ctx do
    registry = %{entries: Map.take(ctx.registry.entries, Selection.consumer_ids())}
    registry = put_in(registry.entries["runtime/host"]["dependencies"], [])
    selection = select(registry, ["test/export_test.exs"])
    assert selection.uncovered == []
    assert selection.aggregate
    assert selection.aggregate_reason =~ "full fallback"
    assert Selection.test_args(selection) == ["--warnings-as-errors"]
  end

  test "shared harness, toolchain, registry, workflow and unknown paths select all", ctx do
    for path <- [
          "lib/elzoo/export.ex",
          "lib/elzoo/check_selection.ex",
          "lib/mix/tasks/check.ex",
          "test/export_test.exs",
          "test/test_helper.exs",
          "config/test.exs",
          "mix.exs",
          "mix.lock",
          ".tool-versions",
          ".github/workflows/symbolic-check.yml",
          "scripts/run-ci-check.sh",
          "registry/catalogue.json",
          "registry/providers.json",
          "spikes/ash_foundation/mix.lock",
          "pieces/unknown/piece/lib/new.ex",
          "pieces/runtime/unit-other/lib/new.ex",
          "docs/unknown.md"
        ] do
      selection = select(ctx.registry, ["pieces/runtime/host/README.md", path])
      assert_all(selection)
      assert selection.aggregate
      assert selection.aggregate_reason =~ "full fallback"
      assert selection.reason =~ inspect(path)
    end
  end

  test "unsafe, malformed, missing and empty inputs never select an empty subset", ctx do
    for paths <- [
          [],
          ["../pieces/runtime/host/README.md"],
          ["/pieces/runtime/host/README.md"],
          ["pieces/runtime/host/../../mix.exs"],
          ["pieces/runtime/host//README.md"],
          ["pieces/runtime/host/"],
          ["pieces\\runtime\\host\\README.md"],
          ["pieces/runtime/host/evil\nname"],
          [<<255>>],
          [nil]
        ] do
      assert_all(select(ctx.registry, paths))
    end

    assert_all(Selection.for_changes(ctx.registry, {:ok, "not a path list"}))
    assert_all(Selection.for_changes(ctx.registry, {:error, "comparison unavailable"}))
  end

  test "selection is deterministic with duplicates and unions", ctx do
    paths = ["pieces/runtime/host/README.md", "pieces/core/port/README.md"]
    left = select(ctx.registry, paths)
    assert left == select(ctx.registry, Enum.reverse(paths ++ paths))
    assert left.selected == ["assembly/ingest-json-unit", "core/port", "runtime/host"]
    assert_partition(left)
  end

  test "default full mode excludes nothing and retains its acceptance marker", ctx do
    selection = Selection.full(ctx.registry)
    assert_all(selection)
    assert Selection.test_args(selection) == ["--warnings-as-errors"]

    assert Selection.report(selection) =~
             "Aggregate shards and whole-catalogue test: selected (all ready IDs)"

    assert Selection.success_marker(selection) == "ELZOO CHECK PASSED"
  end

  test "affected filters exclude only aggregate and skipped per-ID consumers", ctx do
    selection = select(ctx.registry, ["pieces/core/port/README.md"])
    filters = exclusion_filters(selection)
    assert :ok == ExUnit.Filters.eval([], filters, %{}, [])
    assert :ok == ExUnit.Filters.eval([], filters, %{consumer_id: "core/port"}, [])

    for id <- selection.skipped do
      assert {:excluded, _} = ExUnit.Filters.eval([], filters, %{consumer_id: id}, [])
    end

    for tags <- @aggregate_tags,
        do: assert({:excluded, _} = ExUnit.Filters.eval([], filters, tags, []))

    refute Selection.success_marker(selection) =~ "ELZOO CHECK PASSED"
  end

  test "Git changes include commits, staged/unstaged edits, renames, deletions and untracked files",
       ctx do
    root = git_fixture()
    base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
    File.rename!(Path.join(root, "pieces/core/port/a.ex"), Path.join(root, "renamed.ex"))
    git!(root, ["add", "-A"])
    git!(root, ["-c", "commit.gpgsign=false", "commit", "-qm", "rename"])
    File.write!(Path.join(root, "pieces/runtime/unit/u.ex"), "staged")
    git!(root, ["add", "."])
    File.write!(Path.join(root, "pieces/runtime/unit/u.ex"), "unstaged")
    File.rm!(Path.join(root, "pieces/runtime/host/h.ex"))
    File.write!(Path.join(root, "new unknown file.ex"), "new")

    assert {:ok, diff} = Selection.changed_paths(root, base)

    assert diff.paths == [
             "new unknown file.ex",
             "pieces/core/port/a.ex",
             "pieces/runtime/host/h.ex",
             "pieces/runtime/unit/u.ex",
             "renamed.ex"
           ]

    assert diff.base == base
    assert diff.head != base
    assert_all(Selection.from_git(ctx.registry, base, root))
  end

  test "real Git diff can narrow a known Piece; missing base and empty diff select all", ctx do
    root = git_fixture()
    base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
    assert_all(Selection.from_git(ctx.registry, base, root))
    File.write!(Path.join(root, "pieces/runtime/unit/u.ex"), "changed")
    selection = Selection.from_git(ctx.registry, base, root)
    assert selection.selected == ["assembly/ingest-json-unit", "runtime/host"]
    assert selection.comparison =~ base

    for ref <- ["", "missing-ref", "--help"] do
      assert_all(Selection.from_git(ctx.registry, ref, root))
    end

    assert_all(Selection.from_git(ctx.registry, base, Path.join(root, "missing-directory")))
  end

  test "diff.ignoreSubmodules=all does not hide a gitlink from changed_paths or from_git", ctx do
    root = git_fixture()
    base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
    git!(root, ["config", "diff.ignoreSubmodules", "all"])
    File.write!(Path.join(root, "pieces/core/port/README.md"), "doc edit\n")

    git!(root, [
      "update-index",
      "--add",
      "--cacheinfo",
      "160000",
      base,
      "sub/vendor"
    ])

    File.mkdir_p!(Path.join(root, "sub/vendor"))
    git!(root, ["add", "pieces/core/port/README.md"])
    git!(root, ["-c", "commit.gpgsign=false", "commit", "-qm", "add gitlink"])

    assert {:ok, diff} = Selection.changed_paths(root, base)
    assert "sub/vendor" in diff.paths
    assert_all(Selection.from_git(ctx.registry, base, root))
  end

  test "CI runs the full check for every event; the workflow never invokes affected mode" do
    workflow = File.read!(".github/workflows/symbolic-check.yml")
    assert workflow =~ "fetch-depth: 0"
    refute workflow =~ "ELZOO_CHECK_EVENT"
    refute workflow =~ "ELZOO_CHECK_BASE"
    refute workflow =~ "--affected"

    # Five work jobs run the five parts of the full check; together they are the full check.
    # Sharded jobs pass shard index/count through step env (never inline ${{ ... }} in run:).
    steps =
      for [_, step] <-
            Regex.scan(~r/      - name: Run mix check\n(.*?)      - name:/s, workflow) do
        [_, script] = Regex.run(~r/^        run: (.+)\n/m, step)
        {step, script}
      end

    shard_counts = %{"root-a" => "root_count", "aggregate" => "aggregate_count"}

    expected =
      Enum.map(Selection.parts(), fn part ->
        command = "sh scripts/run-ci-check.sh --part #{part}"

        case Map.fetch(shard_counts, part) do
          {:ok, output} ->
            {command <> " --shard \"$SHARD/$SHARD_COUNT\"", output}

          :error ->
            {command, nil}
        end
      end)

    assert Enum.map(steps, &elem(&1, 1)) == Enum.map(expected, &elem(&1, 0))

    for {{step, _script}, {_cmd, output}} <- Enum.zip(steps, expected), output != nil do
      assert step =~ "SHARD: ${{ matrix.shard }}"
      assert step =~ "SHARD_COUNT: ${{ needs.check-plan.outputs.#{output} }}"
    end

    root = git_fixture()
    stub = Path.join(root, "sh")
    File.write!(stub, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
    File.chmod!(stub, 0o755)
    base = "base with spaces; not shell code"

    # A leftover event or base variable must not select affected mode.
    for {{_step, script}, part} <- Enum.zip(steps, Selection.parts()),
        event <- ["pull_request", "push", "workflow_dispatch", "unknown", ""] do
      shard_env =
        case part do
          "aggregate" -> [{"SHARD", "2"}, {"SHARD_COUNT", "5"}]
          "root-a" -> [{"SHARD", "2"}, {"SHARD_COUNT", "4"}]
          _ -> []
        end

      {output, 0} =
        System.cmd("/bin/sh", ["-eu", "-c", script],
          env:
            [
              {"PATH", root <> ":" <> System.fetch_env!("PATH")},
              {"ELZOO_CHECK_EVENT", event},
              {"ELZOO_CHECK_BASE", base}
            ] ++ shard_env
        )

      shard =
        case part do
          "aggregate" -> "--shard\n2/5\n"
          "root-a" -> "--shard\n2/4\n"
          _ -> ""
        end

      assert output == "scripts/run-ci-check.sh\n--part\n#{part}\n" <> shard
    end
  end

  test "resource sampler wrapper forwards arguments and command failure" do
    root = git_fixture()
    File.write!(Path.join(root, "python3"), "#!/bin/sh\nexit 0\n")
    File.write!(Path.join(root, "mix"), "#!/bin/sh\nprintf '%s\\n' \"$@\"\nexit 7\n")
    File.chmod!(Path.join(root, "python3"), 0o755)
    File.chmod!(Path.join(root, "mix"), 0o755)

    for args <- [[], ["--affected", "base with spaces"]] do
      {output, status} =
        System.cmd("/bin/sh", ["scripts/run-ci-check.sh" | args],
          env: [{"PATH", root <> ":" <> System.fetch_env!("PATH")}, {"RUNNER_TEMP", root}]
        )

      assert status == 7
      assert output == Enum.join(["check" | args], "\n") <> "\n"
    end
  end

  defp select(registry, paths), do: Selection.for_changes(registry, {:ok, paths})

  defp assert_all(selection) do
    assert selection.selected == Enum.sort(Selection.consumer_ids())
    assert selection.skipped == []
    assert selection.aggregate
  end

  defp assert_partition(selection) do
    assert Enum.sort(selection.selected ++ selection.skipped) == Enum.sort(Selection.consumer_ids())
    assert MapSet.disjoint?(MapSet.new(selection.selected), MapSet.new(selection.skipped))
  end

  defp exclusion_filters(selection) do
    {opts, [], []} =
      OptionParser.parse(Selection.test_args(selection),
        strict: [exclude: :keep, include: :keep, warnings_as_errors: :boolean]
      )

    opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()
  end

  defp git_fixture(mode \\ :regular) do
    root =
      Path.join(
        System.tmp_dir!(),
        "elzoo-selection-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    git!(root, ["init", "-q"])
    git!(root, ["config", "user.email", "selector-test@example.invalid"])
    git!(root, ["config", "user.name", "Selector test"])

    for path <- ["pieces/core/port/a.ex", "pieces/runtime/unit/u.ex", "pieces/runtime/host/h.ex"] do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), "original")
    end

    git!(root, ["add", "."])
    git!(root, ["-c", "commit.gpgsign=false", "commit", "-qm", "base"])

    if mode != :regular do
      path = "pieces/core/port/a.ex"
      File.rm!(Path.join(root, path))

      case mode do
        :symlink ->
          File.ln_s!("target.ex", Path.join(root, path))
          git!(root, ["add", path])

        :gitlink ->
          sha = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
          File.mkdir!(Path.join(root, path))
          git!(root, ["update-index", "--cacheinfo", "160000,#{sha},#{path}"])
      end

      git!(root, ["-c", "commit.gpgsign=false", "commit", "-qm", "special base"])
    end

    root
  end

  # ELZ-129: `mix check --part ...` runs one of five disjoint parts of the full check.
  test "a part names its markers, filters and report" do
    assert Selection.parts() == ["root-a", "root-b", "aggregate", "consumers-db", "consumers"]

    unsharded = Selection.parts() -- ["aggregate", "root-a"]

    assert Enum.map(unsharded, &Selection.success_marker(Selection.part(&1))) ==
             [
               "ELZOO ROOT B SUITE PASSED",
               "ELZOO CONSUMERS DB PASSED",
               "ELZOO CONSUMERS PASSED"
             ]

    # ELZ-542: the aggregate part runs one shard at a time; its marker names the shard and the digest of its IDs.
    ids = ["family/a", "family/b"]
    digest = Selection.shard_digest(ids)

    shard = fn i ->
      %{mode: :part, part: "aggregate", shard: i, count: 5, ids: ids, digest: digest}
    end

    assert Selection.success_marker(shard.(2)) == "ELZOO AGGREGATE SHARD PASSED 2/5 ids=#{digest}"

    assert digest ==
             Base.encode16(:crypto.hash(:sha256, "family/a\nfamily/b"), case: :lower)

    assert Selection.test_args(shard.(2)) == ["--warnings-as-errors", "--only", "aggregate_shard:2"]

    assert Selection.test_args(shard.(1)) ==
             ["--warnings-as-errors", "--only", "aggregate_shard:1", "--only", "aggregate_whole"]

    assert Selection.report(shard.(2)) =~ "part aggregate, shard 2/5"
    assert Selection.report(shard.(1)) =~ "Whole-catalogue test: selected"
    refute Selection.report(shard.(2)) =~ "Whole-catalogue test"

    # No part prints the marker of the full check, which only the aggregating job prints.
    refute "ELZOO CHECK PASSED" in [
             Selection.success_marker(shard.(1))
             | Enum.map(unsharded, &Selection.success_marker(Selection.part(&1)))
           ]

    for part <- Selection.parts() do
      assert Selection.report(Selection.part(part)) =~ "part #{part}"
      args = Selection.test_args(Selection.part(part))
      assert hd(args) == "--warnings-as-errors"
      %{include: include, exclude: exclude} = Selection.part_filters(part)

      assert Enum.drop(args, 1) ==
               Enum.flat_map(include, &["--only", &1]) ++ Enum.flat_map(exclude, &["--exclude", &1])
    end

    assert_raise FunctionClauseError, fn -> Selection.part("everything") end
  end

  test "no CI part or shard test_args includes --slowest-modules, --slowest or --trace" do
    registry = Elzoo.Registry.load!()
    root_count = length(Selection.root_a_shards())
    aggregate_count = length(Selection.aggregate_shards(registry))
    assert root_count > 0
    assert aggregate_count > 0

    root_shards =
      for i <- 1..root_count do
        {:ok, selection} = Selection.root_a_part("#{i}/#{root_count}")
        selection
      end

    aggregate_shards =
      for i <- 1..aggregate_count do
        {:ok, selection} = Selection.aggregate_part(registry, "#{i}/#{aggregate_count}")
        selection
      end

    selections =
      [
        Selection.full(registry),
        Selection.piece(registry, %{pieces: ["core/port"]}),
        Selection.for_changes(registry, {:ok, ["pieces/core/port/README.md"]})
      ] ++
        Enum.map(Selection.parts(), &Selection.part/1) ++
        root_shards ++
        aggregate_shards

    for selection <- selections do
      args = Selection.test_args(selection)

      for forbidden <- ["--slowest-modules", "--slowest", "--trace"] do
        refute Enum.any?(args, &(&1 == forbidden or String.starts_with?(&1, forbidden <> "="))),
               "#{inspect(selection)} unexpectedly included #{forbidden}: #{inspect(args)}"
      end

      expected_paths = Map.get(selection, :test_paths, [])

      {opts, paths, invalid} =
        OptionParser.parse(args,
          strict: [warnings_as_errors: :boolean, only: :keep, include: :keep, exclude: :keep]
        )

      assert invalid == [], "#{inspect(selection)} has unexpected flags: #{inspect(invalid)}"
      assert paths == expected_paths
      assert Keyword.get_values(opts, :warnings_as_errors) == [true]
    end
  end

  test "the serial database-free consumer keeps each existing gate selection exactly once" do
    id = "assembly/request-route-retry"
    assert Selection.serial_database_free_consumer_ids() == [id]
    refute id in Selection.postgres_consumer_ids()
    tag = "consumer_id:#{id}"
    assert Enum.count(Selection.part_filters("consumers").include, &(&1 == tag)) == 1
    refute tag in Selection.part_filters("consumers-db").include

    registry = Elzoo.Registry.load!()

    affected =
      Selection.for_changes(registry, {:ok, ["pieces/assembly/request-route-retry/README.md"]})

    piece = Selection.piece(registry, %{pieces: [id]})

    for selection <- [Selection.full(registry), affected, piece] do
      assert Enum.count(selection.selected, &(&1 == id)) == 1
      refute id in selection.skipped
      refute id in Map.get(selection, :new_piece_consumers, [])
      refute tag in Selection.test_args(selection)
      refute "new_piece_consumer:#{id}" in Selection.test_args(selection)
    end
  end

  test "the PostgreSQL consumers belong to the consumers-db part and nowhere else" do
    db = Selection.part_filters("consumers-db").include
    rest = Selection.part_filters("consumers").include

    for id <- Selection.postgres_consumer_ids() do
      assert "consumer_id:#{id}" in db
      refute "consumer_id:#{id}" in rest
    end

    assert length(rest) ==
             length(Selection.consumer_ids()) - length(Selection.postgres_consumer_ids())

    assert Enum.all?(
             rest,
             &(&1 in Enum.map(Selection.consumer_ids(), fn id -> "consumer_id:#{id}" end))
           )

    refute "aggregate_shard" in db
    refute "aggregate_whole" in db

    assert Selection.part_filters("aggregate") ==
             %{include: ["aggregate_shard", "aggregate_whole"], exclude: []}

    for part <- ["root-a", "root-b"] do
      assert Selection.part_filters(part).include == []

      assert ["consumer_id", "aggregate_shard", "aggregate_whole" | files] =
               Selection.part_filters(part).exclude

      assert files != []
      assert Enum.all?(files, &String.starts_with?(&1, "file:/"))
    end
  end

  test "mix check refuses an unknown part and other arguments before it runs any stage" do
    assert_raise Mix.Error, ~r/unknown part "everything"/, fn ->
      Mix.Tasks.Check.run(["--part", "everything"])
    end

    assert_raise Mix.Error, ~r/usage: mix check/, fn -> Mix.Tasks.Check.run(["--part"]) end

    assert_raise Mix.Error, ~r/usage: mix check/, fn ->
      Mix.Tasks.Check.run(["--part", "root-a", "--affected", "x"])
    end

    assert_raise Mix.Error, ~r/usage: mix check/, fn -> Mix.Tasks.Check.run(["--bogus"]) end

    # ELZ-542: the aggregate part runs one shard at a time, and the count must be the partition's.
    count = length(Selection.aggregate_shards(Elzoo.Registry.load!()))

    assert_raise Mix.Error, ~r/mix check --part aggregate needs --shard I\/K/, fn ->
      Mix.Tasks.Check.run(["--part", "aggregate"])
    end

    message = "aggregate shard count mismatch: plan K=#{count + 1}, registry K=#{count}"

    assert_raise Mix.Error, ~r/#{Regex.escape(message)}/, fn ->
      Mix.Tasks.Check.run(["--part", "aggregate", "--shard", "1/#{count + 1}"])
    end

    assert_raise Mix.Error, ~r/aggregate shard #{count + 1} is outside 1\.\.#{count}/, fn ->
      Mix.Tasks.Check.run(["--part", "aggregate", "--shard", "#{count + 1}/#{count}"])
    end

    for spec <- ["0/#{count}", "1/#{count}/1"] do
      assert_raise Mix.Error, ~r/malformed --shard/, fn ->
        Mix.Tasks.Check.run(["--part", "aggregate", "--shard", spec])
      end
    end

    root_count = length(Selection.root_a_shards())

    assert_raise Mix.Error, ~r/mix check --part root-a needs --shard I\/K/, fn ->
      Mix.Tasks.Check.run(["--part", "root-a"])
    end

    message = "root-a shard count mismatch: plan K=#{root_count + 1}, repository K=#{root_count}"

    assert_raise Mix.Error, ~r/#{Regex.escape(message)}/, fn ->
      Mix.Tasks.Check.run(["--part", "root-a", "--shard", "1/#{root_count + 1}"])
    end
  end

  # ELZ-542: the aggregate consumer runs as shards of the ready IDs (one rule, two readers).
  defp ids(n),
    do: for(i <- 1..n//1, do: "family/p#{String.pad_leading(Integer.to_string(i), 3, "0")}")

  describe "aggregate shards" do
    test "every ID is in exactly one shard, heavy IDs are alone, and K follows the rule" do
      for {count, expected_n} <- [{0, 0}, {1, 1}, {40, 1}, {41, 2}, {153, 4}] do
        ready = ids(count) ++ ["heavy/one", "heavy/two"]
        constants = %{"shard_size" => 40, "heavy" => ["heavy/two", "heavy/one"]}
        shards = Selection.shard_partition(ready, constants)

        assert length(shards) == 2 + expected_n
        assert Enum.take(shards, 2) == [["heavy/two"], ["heavy/one"]]
        assert Enum.sort(List.flatten(shards)) == Enum.sort(ready)
        assert length(List.flatten(shards)) == length(Enum.uniq(List.flatten(shards)))
        for shard <- shards, do: assert(shard == Enum.sort(shard) and shard != [])

        # Round-robin over the sorted non-heavy IDs: the ID at index i is in shard i rem n.
        for {id, i} <- Enum.with_index(ids(count)),
            do: assert(id in Enum.at(shards, 2 + rem(i, expected_n)))
      end

      assert Selection.shard_partition([], %{"shard_size" => 1, "heavy" => []}) == []
    end

    test "a heavy ID that is not ready, a duplicate heavy entry and a bad shard_size raise" do
      ready = ids(5)

      assert_raise ArgumentError, ~r/heavy ID that is not ready: family\/p999/, fn ->
        Selection.shard_partition(ready, %{"shard_size" => 2, "heavy" => ["family/p999"]})
      end

      assert_raise ArgumentError, ~r/duplicate heavy entry: family\/p001/, fn ->
        Selection.shard_partition(ready, %{
          "shard_size" => 2,
          "heavy" => ["family/p001", "family/p001"]
        })
      end

      for size <- [0, -1, "40", 1.5, nil] do
        assert_raise ArgumentError, ~r/shard_size must be a positive integer/, fn ->
          Selection.shard_partition(ready, %{"shard_size" => size, "heavy" => []})
        end
      end

      for constants <- [%{"shard_size" => 40}, %{"shard_size" => 40, "heavy" => [], "extra" => 1}] do
        assert_raise ArgumentError, ~r/exactly shard_size and heavy/, fn ->
          Selection.shard_partition(ready, constants)
        end
      end
    end

    test "the repository's shards hold every ready ID exactly once" do
      registry = Elzoo.Registry.load!()
      ready = for {id, %{"status" => "ready"}} <- registry.entries, do: id
      shards = Selection.aggregate_shards(registry)
      flat = List.flatten(shards)

      missing = Enum.sort(ready) -- Enum.sort(flat)
      assert missing == [], "ready IDs in no shard: #{inspect(missing)}"
      assert Enum.sort(flat) == Enum.sort(ready)
      assert length(flat) == length(Enum.uniq(flat)), "an ID is in two shards"

      for id <- Selection.aggregate_constants()["heavy"],
          do: assert([id] in shards, "#{id} is not alone in its shard")
    end

    test "scripts/aggregate-shards.py gives the same shards and digests, ID for ID" do
      {output, 0} = System.cmd("python3", ["scripts/aggregate-shards.py", "list"])
      %{"shards" => python, "digests" => digests} = Jason.decode!(output)
      elixir = Selection.aggregate_shards(Elzoo.Registry.load!())

      assert length(python) == length(elixir)

      for {{py, ex}, i} <- Enum.with_index(Enum.zip(python, elixir), 1) do
        assert py == ex,
               "shard #{i} differs: only in Python #{inspect(py -- ex)}, only in Elixir #{inspect(ex -- py)}"
      end

      assert digests == Enum.map(elixir, &Selection.shard_digest/1)
    end

    test "a shard selection is refused unless its count and index fit the partition" do
      registry = Elzoo.Registry.load!()
      shards = Selection.aggregate_shards(registry)
      count = length(shards)

      assert {:ok, selection} = Selection.aggregate_part(registry, "1/#{count}")
      assert selection.ids == hd(shards)
      assert selection.digest == Selection.shard_digest(hd(shards))

      assert {:error, "aggregate shard count mismatch: plan K=#{count - 1}, registry K=#{count}"} ==
               Selection.aggregate_part(registry, "1/#{count - 1}")

      assert {:error, _} = Selection.aggregate_part(registry, "#{count + 1}/#{count}")
      assert {:error, _} = Selection.aggregate_part(registry, "0/#{count}")

      for spec <- ["1", "a/b", "1/#{count}/1", "", "-1/#{count}"],
          do: assert({:error, "malformed --shard" <> _} = Selection.aggregate_part(registry, spec))
    end
  end

  describe "root-a shards" do
    test "the count follows the root constants even at the shard size boundary" do
      for {count, expected} <- [{0, 0}, {1, 1}, {60, 1}, {61, 2}, {153, 3}] do
        members = ids(count)
        shards = Selection.piece_shards(members, 60, [])
        assert length(shards) == expected
        assert Enum.sort(List.flatten(shards)) == members
      end

      assert_raise ArgumentError, ~r/heavy ID/, fn ->
        Selection.piece_shards(ids(61), 60, ["family/missing"])
      end
    end

    test "Python and Elixir produce identical root shards and directory digests" do
      {output, 0} = System.cmd("python3", ["scripts/aggregate-shards.py", "list"])
      %{"root_shards" => python, "root_digests" => digests} = Jason.decode!(output)
      elixir = Selection.root_a_shards()
      assert python == elixir
      assert digests == Enum.map(elixir, &Selection.shard_digest/1)
      members = List.flatten(elixir)
      assert Enum.uniq(members) == members

      for id <- Selection.aggregate_constants()["root_heavy"] do
        assert ["pieces/#{id}"] in elixir
      end
    end

    test "only Mix-discoverable Piece tests outside root-b supply root IDs" do
      root = git_fixture()

      files = [
        "pieces/assembly/run-engine/test/elzoo/run_engine_test.exs",
        "pieces/examples-only/piece/examples/nested/sample_test.exs",
        "pieces/visible/piece/examples/sample_test.exs",
        "pieces/visible/piece/test/live_test.exs",
        "pieces/hidden-only/piece/.scratch/sample_test.exs",
        "test/root_test.exs"
      ]

      for path <- files do
        full_path = Path.join(root, path)
        File.mkdir_p!(Path.dirname(full_path))
        File.write!(full_path, "")
      end

      for {path, body} <- [
            {"registry/catalogue.json", %{entries: [%{id: "visible/piece", status: "ready"}]}},
            {"test/support/aggregate_shards.json",
             %{shard_size: 2, heavy: [], root_shard_size: 1, root_heavy: []}}
          ] do
        full_path = Path.join(root, path)
        File.mkdir_p!(Path.dirname(full_path))
        File.write!(full_path, Jason.encode!(body))
      end

      {output, 0} = System.cmd("python3", ["scripts/aggregate-shards.py", "list", root])
      %{"root_shards" => python, "root_digests" => digests} = Jason.decode!(output)
      assert Selection.root_a_shards(root) == [["pieces/visible/piece"]]
      assert python == [["pieces/visible/piece"]]
      assert digests == [Selection.shard_digest(["pieces/visible/piece"])]
    end

    test "the shard selection names the directories and assigns the Ash spike once" do
      shards = Selection.root_a_shards()
      count = length(shards)

      for {directories, index} <- Enum.with_index(shards, 1) do
        assert {:ok, selection} = Selection.root_a_part("#{index}/#{count}")
        assert selection.dirs == directories
        assert Selection.ash_spike?(selection) == (index == 1)

        assert Selection.success_marker(selection) ==
                 "ELZOO ROOT A SHARD PASSED #{index}/#{count} dirs=#{Selection.shard_digest(directories)}"
      end

      assert {:error, _} = Selection.root_a_part("#{count + 1}/#{count}")
      assert {:error, _} = Selection.root_a_part("0/#{count}")
    end
  end

  # Small gate (`mix check --piece BASE`): a selected check of a Piece-only change.
  describe "piece mode" do
    test "a changed ready Piece selects its tests, its dependants, the root list and its consumers",
         ctx do
      root = piece_tree(["runtime/unit", "runtime/host", "assembly/ingest-json-unit", "core/port"])
      selection = Selection.piece(ctx.registry, %{pieces: ["runtime/unit"], comparison: "c"}, root)

      assert selection.mode == :piece
      assert selection.changed == ["runtime/unit"]
      assert selection.new == []
      assert selection.affected == ["assembly/ingest-json-unit", "runtime/host", "runtime/unit"]
      assert selection.selected == ["assembly/ingest-json-unit", "runtime/host"]
      assert_partition(selection)

      assert selection.test_paths ==
               [
                 "pieces/assembly/ingest-json-unit/test",
                 "pieces/runtime/host/test",
                 "pieces/runtime/unit/test"
               ] ++ Selection.piece_root_tests()

      # An unrelated Piece with a test directory is not selected.
      refute "pieces/core/port/test" in selection.test_paths
    end

    test "all ordinary root inputs are declared for every Piece-only change" do
      registry = Elzoo.Registry.load!()

      for paths <- [
            ["pieces/assembly/checked-command/test/elzoo/checked_command_test.exs"],
            ["pieces/integration/sql/test/support/durable_log_postgres_test_helper.exs"],
            ["pieces/state/new-one/README.md"],
            ["pieces/core/port/piece.json", "pieces/state/new-one/README.md"]
          ] do
        assert {:ok, ids} = Selection.classify_piece_paths(paths)
        selection = Selection.piece(registry, %{pieces: ids})
        args = Selection.test_args(selection)
        assert "test" in args
        assert :ok = Selection.validate_piece_test_args!(selection, args)
      end
    end

    test "the pre-suite guard refuses missing root coverage and filters that exclude ordinary tests",
         ctx do
      selection = Selection.piece(ctx.registry, %{pieces: ["core/port"]})
      args = Selection.test_args(selection)
      assert :ok = Selection.validate_piece_test_args!(selection, args)

      for bad_args <- [
            List.delete(args, "test"),
            List.delete(args, "test") ++ ["test/registry_test.exs", "test/export_test.exs"],
            [
              "--exclude",
              "file:#{Path.expand("test/checked_command_copy_support_test.exs")}" | args
            ],
            ["--only", "consumer_id:core/port" | args],
            args ++ ["test/checked_command_copy_support_test.exs:12"]
          ] do
        assert_raise Mix.Error, ~r/Piece root coverage is incomplete/, fn ->
          Selection.validate_piece_test_args!(selection, bad_args)
        end
      end
    end

    test "Mix discovers a new nested ordinary root test that reads a Piece input", ctx do
      root = piece_tree([])
      input = Path.join(root, "pieces/state/new-one/input.txt")
      File.mkdir_p!(Path.dirname(input))
      File.write!(input, "expected")
      File.mkdir_p!(Path.join(root, "test/nested"))

      File.write!(Path.join(root, "mix.exs"), """
      defmodule RootInputFixture.MixProject do
        use Mix.Project
        def project, do: [app: :root_input_fixture, version: "0.1.0", test_paths: ["test", "pieces"],
                          test_ignore_filters: #{inspect(Mix.Project.config()[:test_ignore_filters])}]
      end
      """)

      File.write!(Path.join(root, "test/test_helper.exs"), "ExUnit.start()\n")
      File.write!(Path.join(root, "pieces/test_helper.exs"), "")

      File.write!(Path.join(root, "test/nested/input_test.exs"), """
      defmodule RootInputFixtureTest do
        use ExUnit.Case
        test "nested root input" do
          assert File.read!("pieces/state/new-one/input.txt") == "expected"
        end
      end
      """)

      assert {:ok, ids} = Selection.classify_piece_paths(["pieces/state/new-one/input.txt"])
      selection = Selection.piece(ctx.registry, %{pieces: ids}, root)
      args = Selection.test_args(selection)
      assert :ok = Selection.validate_piece_test_args!(selection, args, root)

      run = fn ->
        System.cmd("mix", ["test", "--trace" | args],
          cd: root,
          stderr_to_stdout: true,
          env: [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
        )
      end

      assert {output, 0} = run.()
      assert output =~ "nested root input"
      assert output =~ "Result: 1 passed"

      File.write!(input, "wrong")
      assert {output, 2} = run.()
      assert output =~ "nested root input"
      assert output =~ ~s(left:  "wrong")
      assert output =~ "Failed: 1 test"
      refute output =~ Selection.success_marker(selection)
    end

    test "a new Piece directory has no dependants and no consumer; its own tests run", ctx do
      root = piece_tree(["state/new-one"])
      selection = Selection.piece(ctx.registry, %{pieces: ["state/new-one"]}, root)
      assert selection.new == ["state/new-one"]
      assert selection.affected == []
      assert selection.selected == []
      assert selection.skipped == Enum.sort(Selection.consumer_ids())
      assert hd(selection.test_paths) == "pieces/state/new-one/test"
    end

    test "a changed Piece without a test directory adds no path; the root list always runs", ctx do
      root = piece_tree([])
      selection = Selection.piece(ctx.registry, %{pieces: ["workflow/approval"]}, root)
      assert selection.affected == ["workflow/approval"]
      assert selection.test_paths == Selection.piece_root_tests()
    end

    test "the filters exclude the aggregate and unselected consumers and keep every other test",
         ctx do
      root = piece_tree(["core/port"])
      selection = Selection.piece(ctx.registry, %{pieces: ["core/port"]}, root)
      args = Selection.test_args(selection)
      assert hd(args) == "--warnings-as-errors"
      refute "--only" in args
      refute "--include" in args

      {opts, paths, []} =
        OptionParser.parse(args, strict: [exclude: :keep, warnings_as_errors: :boolean])

      assert paths == selection.test_paths
      filters = opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()
      assert :ok == ExUnit.Filters.eval([], filters, %{}, [])
      assert :ok == ExUnit.Filters.eval([], filters, %{consumer_id: "core/port"}, [])

      for tags <- @aggregate_tags,
          do: assert({:excluded, _} = ExUnit.Filters.eval([], filters, tags, []))

      for id <- selection.skipped do
        assert {:excluded, _} = ExUnit.Filters.eval([], filters, %{consumer_id: id}, [])
      end
    end

    # ELZ-224: the hosted job check-plan runs this guard for every pull request; only the small gate runs it
    # beside the tests, so a Piece task sees a failure before a push.
    test "small_gate_runs_the_classifier_guard: the stage is in piece mode and in no other mode",
         ctx do
      guard = {"classifier_guard", "python3", ["scripts/test-ci-change-class.py"]}
      assert File.regular?("scripts/test-ci-change-class.py")

      piece = Selection.piece(ctx.registry, %{pieces: ["core/port"]}, piece_tree([]))
      assert Selection.guards(piece) == [guard]

      assert Selection.report(piece) =~
               "Guard before the tests: classifier_guard (python3 scripts/test-ci-change-class.py)"

      others =
        [Selection.full(ctx.registry), select(ctx.registry, ["pieces/core/port/README.md"])] ++
          Enum.map(Selection.parts(), &Selection.part/1)

      assert length(others) == 7
      for other <- others, do: assert(Selection.guards(other) == [], inspect(other.mode))
    end

    test "the aggregate consumer never runs, also when an affected ID has no per-ID consumer",
         ctx do
      root = piece_tree(["workflow/approval"])
      selection = Selection.piece(ctx.registry, %{pieces: ["workflow/approval"]}, root)
      assert selection.selected == []
      assert "--exclude" in Selection.test_args(selection)

      [flag | pairs] = Selection.test_args(selection) -- selection.test_paths
      assert flag == "--warnings-as-errors"
      assert ["--exclude", "aggregate_shard"] in Enum.chunk_every(pairs, 2)
      assert ["--exclude", "aggregate_whole"] in Enum.chunk_every(pairs, 2)

      report = Selection.report(selection)
      assert report =~ "Aggregate shards and whole-catalogue test: not run in piece mode"
      assert report =~ ~r/^LIMIT: a selected check, not the full check: .*runs on main/m
    end

    # ELZ-153: test/test_helper.exs excludes the tag `new_piece_consumer`; piece mode includes it for the
    # ready IDs that the change touches and that have no per-ID consumer in the inventory (ELZ-463: also
    # one that was ready at the base).
    test "a changed ready ID outside the inventory gets a consumer of its own; no other ID does",
         ctx do
      registry =
        put_in(ctx.registry, [:entries, "workflow/approval", "dependencies"], ["core/port"])

      root = piece_tree([])

      # A dependant of a changed ID, a changed directory that is not a ready ID and a changed ID of the
      # inventory get none.
      none = Selection.piece(registry, %{pieces: ["core/port", "state/new-one"]}, root)

      assert none.affected == ["core/port", "workflow/approval"]
      assert none.new == ["state/new-one"]
      assert none.new_piece_consumers == []
      refute "--include" in Selection.test_args(none)

      changed = ["workflow/approval", "runtime/unit", "core/port"]
      selection = Selection.piece(registry, %{pieces: changed}, root)
      assert selection.new_piece_consumers == ["runtime/unit", "workflow/approval"]
      assert selection.selected == ["assembly/ingest-json-unit", "core/port", "runtime/host"]
      args = Selection.test_args(selection)
      refute "--only" in args

      {opts, paths, []} =
        OptionParser.parse(args,
          strict: [include: :keep, exclude: :keep, warnings_as_errors: :boolean]
        )

      assert paths == selection.test_paths

      assert Keyword.get_values(opts, :include) ==
               ["new_piece_consumer:runtime/unit", "new_piece_consumer:workflow/approval"]

      include = opts |> Keyword.get_values(:include) |> ExUnit.Filters.parse()

      exclude =
        (opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()) ++ [:new_piece_consumer]

      eval = &ExUnit.Filters.eval(include, exclude, &1, [])
      for id <- selection.new_piece_consumers, do: assert(:ok == eval.(%{new_piece_consumer: id}))
      assert {:excluded, _} = eval.(%{new_piece_consumer: "state/new-one"})
      for tags <- @aggregate_tags, do: assert({:excluded, _} = eval.(tags))
      for id <- selection.skipped, do: assert({:excluded, _} = eval.(%{consumer_id: id}))
      for id <- selection.selected, do: assert(:ok == eval.(%{consumer_id: id}))
      assert :ok == eval.(%{})

      report = Selection.report(selection)

      assert report =~
               "Changed ready IDs without a per-ID consumer, each run in a copied consumer of its own with " <>
                 "its own tests only (2): [\"runtime/unit\", \"workflow/approval\"]"

      assert report =~ ~r/^LIMIT: a selected check, not the full check: .*runs on main/m

      assert report =~
               ~r/^LIMIT: .*the own consumer of a changed Piece runs the tests of that Piece only/m
    end

    # ELZ-463 (it replaces ELZ-153's `changed_piece_gets_none`): a changed Piece that was ready at the base
    # gets a consumer of its own as well.
    test "a ready Piece of the base outside the inventory gets a consumer of its own when it changes",
         ctx do
      root = piece_tree(["workflow/approval"])
      manifest = Path.join(root, "pieces/workflow/approval/piece.json")
      File.write!(manifest, ~s({"id": "workflow/approval", "status": "ready"}\n))
      record_change(root, :committed)
      base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()

      File.write!(Path.join(root, "pieces/workflow/approval/lib.ex"), "changed")

      assert {:ok, %{pieces: ["workflow/approval"]} = changes} =
               Selection.piece_changes(base, root)

      selection = Selection.piece(ctx.registry, changes, root)
      assert selection.affected == ["workflow/approval"]
      assert selection.new_piece_consumers == ["workflow/approval"]

      assert Selection.test_args(selection) ==
               [
                 "--warnings-as-errors",
                 "--exclude",
                 "aggregate_shard",
                 "--exclude",
                 "aggregate_whole"
               ] ++
                 Enum.flat_map(
                   Enum.sort(Selection.consumer_ids()),
                   &["--exclude", "consumer_id:#{&1}"]
                 ) ++
                 ["--include", "new_piece_consumer:workflow/approval"] ++
                 ["pieces/workflow/approval/test" | Selection.piece_root_tests()]

      assert Selection.report(selection) =~ "its own tests only (1): [\"workflow/approval\"]"
    end

    test "a Piece without a ready piece.json at the base is a changed ID like any other", ctx do
      root = piece_tree([])

      for {id, bytes} <- [
            {"workflow/approval", ~s({"status": "ready"})},
            {"runtime/unit", ~s({"status": "planned"})},
            {"runtime/host", "not JSON"}
          ] do
        File.mkdir_p!(Path.join([root, "pieces", id]))
        File.write!(Path.join([root, "pieces", id, "piece.json"]), bytes)
      end

      record_change(root, :committed)
      base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()

      # At the head all four are ready IDs of the registry; `core/port` has no piece.json at the base and
      # `state/new-one` has no directory there.
      # The head manifest adds a key that is not prose, so the change of workflow/approval (ready at the base) is
      # not prose only and keeps its own consumer.
      for id <- ["workflow/approval", "runtime/unit", "runtime/host", "core/port", "state/new-one"] do
        File.mkdir_p!(Path.join([root, "pieces", id]))

        File.write!(
          Path.join([root, "pieces", id, "piece.json"]),
          ~s({"status": "ready", "kind": "operator"}\n)
        )
      end

      for state <- [:working, :staged, :committed] do
        record_change(root, state)
        assert {:ok, changes} = Selection.piece_changes(base, root)

        assert changes.pieces ==
                 ["core/port", "runtime/host", "runtime/unit", "state/new-one", "workflow/approval"]

        # Ready at the head and outside the inventory: `runtime/unit` and (ELZ-463: ready at the base too)
        # `workflow/approval`. `runtime/host` and `core/port` are in the inventory, `state/new-one` is no
        # ready ID of the registry.
        assert Selection.piece(ctx.registry, changes, root).new_piece_consumers ==
                 ["runtime/unit", "workflow/approval"]
      end
    end

    test "a change of a Piece of the inventory selects the test arguments of before ELZ-153", ctx do
      root = piece_tree(["core/port"])

      selection = Selection.piece(ctx.registry, %{pieces: ["core/port"]}, root)
      assert selection.new_piece_consumers == []

      assert Selection.test_args(selection) ==
               [
                 "--warnings-as-errors",
                 "--exclude",
                 "aggregate_shard",
                 "--exclude",
                 "aggregate_whole"
               ] ++
                 Enum.flat_map(
                   Enum.sort(Selection.consumer_ids() -- ["core/port"]),
                   &["--exclude", "consumer_id:#{&1}"]
                 ) ++ ["pieces/core/port/test" | Selection.piece_root_tests()]
    end

    test "the marker differs from every other marker and is never the full marker", ctx do
      selection = Selection.piece(ctx.registry, %{pieces: ["core/port"]}, piece_tree([]))
      marker = Selection.success_marker(selection)
      assert marker =~ ~r/^ELZOO PIECE CHECK PASSED /

      {:ok, shard} =
        Selection.aggregate_part(
          Elzoo.Registry.load!(),
          "1/#{length(Selection.aggregate_shards(Elzoo.Registry.load!()))}"
        )

      {:ok, root_shard} = Selection.root_a_part("1/#{length(Selection.root_a_shards())}")

      others =
        [
          Selection.full(ctx.registry),
          select(ctx.registry, ["pieces/core/port/README.md"]),
          shard,
          root_shard
        ] ++
          Enum.map(Selection.parts() -- ["aggregate", "root-a"], &Selection.part/1)

      for other <- others, do: refute(marker == Selection.success_marker(other))
      refute marker =~ "ELZOO CHECK PASSED"
      refute marker =~ "ELZOO AFFECTED CHECK PASSED"
      refute marker =~ ~r/\b(full check passed|verified|accepted)\b/i
    end

    test "the real registry: a change of core/port selects existing test directories only" do
      registry = Elzoo.Registry.load!()
      selection = Selection.piece(registry, %{pieces: ["core/port"]})
      assert "core/port" in selection.affected
      assert length(selection.affected) > 1
      assert "core/port" in selection.selected
      for path <- selection.test_paths, do: assert(File.exists?(path), path)
    end

    test "the classifier of the workflow decides which paths the mode takes" do
      assert {:ok, ["core/port", "state/new-one"]} =
               Selection.classify_piece_paths([
                 "pieces/core/port/lib/x.ex",
                 "pieces/state/new-one/README.md",
                 "LEDGER.md",
                 "registry/catalogue.json"
               ])

      for path <- [
            "lib/elzoo/export.ex",
            "test/registry_test.exs",
            "mix.exs",
            "mix.lock",
            "config/config.exs",
            "pieces/test_helper.exs",
            "scripts/run-ci-check.sh",
            ".github/workflows/symbolic-check.yml"
          ] do
        assert {:error, reason} = Selection.classify_piece_paths(["pieces/core/port/x.ex", path])
        assert reason =~ "outside the Piece-only class"
        assert reason =~ path
      end

      assert {:error, reason} = Selection.classify_piece_paths(["LEDGER.md"])
      assert reason =~ "no changed path below pieces/"

      assert {:error, _} =
               Selection.classify_piece_paths(["pieces/core/port/x.ex"], "scripts/missing.py")
    end

    test "Git changes: a Piece change passes; a shared path, a symlink, a bad base and no change refuse" do
      root = git_fixture()
      base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
      assert {:error, "empty changed-path set"} = Selection.piece_changes(base, root)

      File.write!(Path.join(root, "pieces/core/port/a.ex"), "changed")

      assert {:ok, %{pieces: ["core/port"], comparison: comparison}} =
               Selection.piece_changes(base, root)

      assert comparison =~ base

      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/shared.ex"), "new")
      assert {:error, reason} = Selection.piece_changes(base, root)
      assert reason =~ "lib/shared.ex"
      File.rm!(Path.join(root, "lib/shared.ex"))

      File.ln_s!("a.ex", Path.join(root, "pieces/core/port/link.ex"))
      assert {:error, reason} = Selection.piece_changes(base, root)
      assert reason =~ "symlink"
      File.rm!(Path.join(root, "pieces/core/port/link.ex"))

      assert {:ok, _} = Selection.piece_changes(base, root)

      for ref <- ["", "missing-ref", "--help"] do
        assert {:error, _} = Selection.piece_changes(ref, root)
      end
    end

    test "piece_changes refuses registry/catalogue.json edits outside changed pieces" do
      root = git_fixture()

      base_cat =
        Jason.encode!(%{
          "schema_version" => 1,
          "entries" => [
            %{"id" => "core/port", "status" => "ready", "summary" => "Port."},
            %{"id" => "state/other", "status" => "planned", "summary" => "Other."}
          ]
        }) <> "\n"

      File.mkdir_p!(Path.join(root, "registry"))
      File.write!(Path.join(root, "registry/catalogue.json"), base_cat)
      git!(root, ["add", "-A"])
      git!(root, ["-c", "commit.gpgsign=false", "commit", "-qm", "base cat"])
      cat_base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()

      File.write!(Path.join(root, "pieces/core/port/a.ex"), "changed again")

      promoted_cat =
        Jason.encode!(%{
          "schema_version" => 1,
          "entries" => [
            %{"id" => "core/port", "status" => "ready", "summary" => "Port."},
            %{"id" => "state/other", "status" => "ready", "summary" => "Other."}
          ]
        }) <> "\n"

      File.write!(Path.join(root, "registry/catalogue.json"), promoted_cat)

      assert {:error, reason} = Selection.piece_changes(cat_base, root)
      assert reason =~ "state/other"

      own_cat =
        Jason.encode!(%{
          "schema_version" => 1,
          "entries" => [
            %{"id" => "core/port", "status" => "ready", "summary" => "Port updated."},
            %{"id" => "state/other", "status" => "planned", "summary" => "Other."}
          ]
        }) <> "\n"

      File.write!(Path.join(root, "registry/catalogue.json"), own_cat)
      assert {:ok, %{pieces: ["core/port"]}} = Selection.piece_changes(cat_base, root)
    end

    test "a deleted tracked symlink refuses in working, staged and committed changes" do
      for state <- [:working, :staged, :committed] do
        root = git_fixture(:symlink)
        base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
        assert git!(root, ["ls-tree", base, "--", "pieces/core/port/a.ex"]) =~ "120000"
        File.rm!(Path.join(root, "pieces/core/port/a.ex"))
        record_change(root, state)
        assert {:error, _} = Selection.piece_changes(base, root)
      end
    end

    test "a tracked symlink replaced by a regular file refuses in working, staged and committed changes" do
      for state <- [:working, :staged, :committed] do
        root = git_fixture(:symlink)
        base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
        File.rm!(Path.join(root, "pieces/core/port/a.ex"))
        File.write!(Path.join(root, "pieces/core/port/a.ex"), "regular replacement")
        record_change(root, state)
        assert {:error, _} = Selection.piece_changes(base, root)
      end
    end

    test "a removed tracked gitlink refuses in working, staged and committed changes" do
      for state <- [:working, :staged, :committed] do
        root = git_fixture(:gitlink)
        base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
        assert git!(root, ["ls-tree", base, "--", "pieces/core/port/a.ex"]) =~ "160000"
        File.rmdir!(Path.join(root, "pieces/core/port/a.ex"))
        record_change(root, state)
        assert {:error, _} = Selection.piece_changes(base, root)
      end
    end

    test "an ordinary tracked file deletion still selects its Piece in working, staged and committed changes" do
      for state <- [:working, :staged, :committed] do
        root = git_fixture()
        base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()
        File.rm!(Path.join(root, "pieces/core/port/a.ex"))
        record_change(root, state)
        assert {:ok, %{pieces: ["core/port"]}} = Selection.piece_changes(base, root)
      end
    end

    test "CI runs the small gate in its own step with the first parent of the merge as the base" do
      workflow = File.read!(".github/workflows/symbolic-check.yml")

      [[_, step]] =
        Regex.scan(~r/      - name: Run the small gate\n(.*?)      - name:/s, workflow)

      [_, script] = Regex.run(~r/^        run: (.+)\n/m, step)
      assert script == "sh scripts/run-ci-check.sh --piece HEAD^1"

      root = git_fixture()
      stub = Path.join(root, "sh")
      File.write!(stub, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
      File.chmod!(stub, 0o755)

      {output, 0} =
        System.cmd("/bin/sh", ["-eu", "-c", script],
          env: [{"PATH", root <> ":" <> System.fetch_env!("PATH")}]
        )

      assert output == "scripts/run-ci-check.sh\n--piece\nHEAD^1\n"
    end

    test "mix check --piece refuses a bad comparison before any stage, and odd arguments" do
      assert_raise Mix.Error, ~r/mix check --piece refuses/, fn ->
        Mix.Tasks.Check.run(["--piece", "refs/heads/elzoo-small-gate-no-such-ref"])
      end

      assert_raise Mix.Error, ~r/usage: mix check/, fn -> Mix.Tasks.Check.run(["--piece"]) end

      assert_raise Mix.Error, ~r/usage: mix check/, fn ->
        Mix.Tasks.Check.run(["--piece", "x", "--part", "root"])
      end

      assert_raise Mix.Error, ~r/usage: mix check/, fn ->
        Mix.Tasks.Check.run(["--piece", "x", "--affected", "x"])
      end
    end
  end

  # The own consumer of a changed ready Piece outside the inventory is skipped only when its Git-backed change since
  # the base is prose only: the README and the contract, limits, grounding and operations of piece.json, with status
  # "ready" on both sides and every other key and file unchanged. Piece tests and per-ID consumers never change, and
  # a path-only selection or a selection without a base keeps every own consumer.
  @prose_id "workflow/approval"
  @readme "README.md"
  @prose_manifest %{
    "schema_version" => 1,
    "id" => "workflow/approval",
    "kind" => "operator",
    "status" => "ready",
    "license" => "Apache-2.0",
    "coverage" => "standalone",
    "files" => ["lib/approval.ex", "cure/approval.cure"],
    "dependencies" => ["core/port"],
    "providers" => ["elixir"],
    "applications" => ["logger"],
    "install_configuration" => [%{"key" => "timeout", "default" => 5}],
    "contract" => ["approve or refuse"],
    "limits" => ["no persistence"],
    "grounding" => [
      %{"kind" => "test", "claim" => "refusal", "reference" => "test/approval_test.exs"}
    ],
    "operations" => %{"telemetry" => [], "config" => [], "control" => []}
  }

  @prose_row %{
    "id" => "workflow/approval",
    "summary" => "Approval.",
    "disposition" => "adapt",
    "phase" => "demand-led",
    "status" => "ready",
    "manifest" => "pieces/workflow/approval/piece.json"
  }
  @other_row %{
    "id" => "runtime/unit",
    "summary" => "Unit.",
    "disposition" => "adapt",
    "phase" => "demand-led",
    "status" => "ready",
    "manifest" => "pieces/runtime/unit/piece.json"
  }

  describe "prose-only own consumers" do
    test "the prose fields are exactly contract, limits, grounding and operations" do
      assert Selection.prose_fields() == ~w(contract limits grounding operations)
    end

    test "a README-only change skips the own consumer in every Git-backed caller and keeps the rest",
         ctx do
      for state <- [:working, :staged, :committed] do
        {root, base} = prose_tree()
        write_piece_file(root, @readme, "# Approval\n\nNew prose.\n")
        record_change(root, state)
        assert Selection.prose_only_piece?(root, base, @prose_id)
        assert_own(ctx, root, base, [], [@prose_id])
      end
    end

    test "a change of contract, limits, grounding or operations, alone or with the README, skips",
         ctx do
      for field <- ~w(contract limits grounding operations), readme? <- [false, true] do
        {root, base} = prose_tree()
        write_manifest(root, Map.put(@prose_manifest, field, ["changed #{field}"]))
        if readme?, do: write_piece_file(root, @readme, "changed")
        assert_own(ctx, root, base, [], [@prose_id])
      end

      # A pure reformat of piece.json decodes to the same object.
      {root, base} = prose_tree()
      write_piece_file(root, "piece.json", Jason.encode!(@prose_manifest))
      assert_own(ctx, root, base, [], [@prose_id])
    end

    test "a change of any other piece.json key keeps the own consumer", ctx do
      keys =
        ~w(files dependencies providers applications install_configuration status id kind license coverage
           schema_version)

      manifests =
        Enum.map(keys, &Map.put(@prose_manifest, &1, changed_value(@prose_manifest[&1]))) ++
          [
            Map.put(@prose_manifest, "status", "deprecated"),
            Map.put(@prose_manifest, "notes", "a new key"),
            Map.delete(@prose_manifest, "applications")
          ]

      for manifest <- manifests do
        {root, base} = prose_tree()
        write_manifest(root, Map.put(manifest, "contract", ["changed contract"]))
        refute Selection.prose_only_piece?(root, base, @prose_id), inspect(manifest)
        assert_own(ctx, root, base, [@prose_id], [])
      end
    end

    test "any other file below the Piece keeps the own consumer, modified or new", ctx do
      relatives =
        ~w(lib/approval.ex test/approval_test.exs cure/approval.cure examples/basic.exs lib/new.ex
           test/new_test.exs cure/new.cure examples/new.exs NOTES.md)

      for relative <- relatives, state <- [:working, :committed] do
        {root, base} = prose_tree()
        write_piece_file(root, @readme, "changed")
        write_piece_file(root, relative, "changed")
        record_change(root, state)
        refute Selection.prose_only_piece?(root, base, @prose_id), "#{relative} #{state}"
        assert_own(ctx, root, base, [@prose_id], [])
      end
    end

    test "a deleted, renamed or re-moded README or piece.json keeps the own consumer", ctx do
      readme = &piece_path(&1, @readme)
      manifest = &piece_path(&1, "piece.json")

      changes = [
        fn root -> File.rm!(readme.(root)) end,
        fn root -> File.rm!(manifest.(root)) end,
        fn root -> File.rename!(readme.(root), piece_path(root, "README.markdown")) end,
        fn root -> File.rename!(manifest.(root), piece_path(root, "manifest.json")) end,
        fn root -> File.chmod!(readme.(root), 0o755) end,
        fn root -> File.chmod!(manifest.(root), 0o755) end
      ]

      for {change, index} <- Enum.with_index(changes), state <- [:working, :committed] do
        {root, base} = prose_tree()
        change.(root)
        record_change(root, state)
        refute Selection.prose_only_piece?(root, base, @prose_id), "change #{index} #{state}"
        assert_own(ctx, root, base, [@prose_id], [])
      end
    end

    test "a README or piece.json replaced by a symlink keeps the own consumer", ctx do
      for name <- [@readme, "piece.json"], state <- [:working, :committed] do
        {root, base} = prose_tree()
        File.rename!(piece_path(root, name), piece_path(root, "target"))
        File.ln_s!("target", piece_path(root, name))
        record_change(root, state)
        refute Selection.prose_only_piece?(root, base, @prose_id), "#{name} #{state}"
        # The small gate refuses a symlink; the full-suite callers keep the own consumer.
        assert {:error, _} = Selection.piece_changes(base, root)
        assert Selection.from_git(ctx.registry, base, root).new_piece_consumers == [@prose_id]
        assert {:ok, script} = Selection.changed_piece_consumers(ctx.registry, base, root)
        assert script.new_piece_consumers == [@prose_id]
      end
    end

    test "a newly ready Piece or a malformed base or head manifest keeps the own consumer", ctx do
      ready = Jason.encode!(@prose_manifest)

      bases = [
        Jason.encode!(Map.put(@prose_manifest, "status", "planned")),
        Jason.encode!(Map.delete(@prose_manifest, "status")),
        "not JSON",
        "[]",
        ~s("ready"),
        :none,
        :absent
      ]

      for bytes <- bases do
        {root, base} = prose_tree(bytes)
        write_piece(root)
        write_piece_file(root, "piece.json", ready)
        refute Selection.prose_only_piece?(root, base, @prose_id), inspect(bytes)
        assert_own(ctx, root, base, [@prose_id], [])
      end

      # Not ready on either side, with a prose change only.
      planned = Jason.encode!(Map.put(@prose_manifest, "status", "planned"))
      {root, base} = prose_tree(planned)
      write_piece_file(root, @readme, "changed")
      refute Selection.prose_only_piece?(root, base, @prose_id)
      assert_own(ctx, root, base, [@prose_id], [])

      for bytes <- ["not JSON", "[]", Jason.encode!(Map.put(@prose_manifest, "status", "planned"))] do
        {root, base} = prose_tree()
        write_piece_file(root, "piece.json", bytes)
        refute Selection.prose_only_piece?(root, base, @prose_id), bytes
        assert_own(ctx, root, base, [@prose_id], [])
      end
    end

    test "a changed catalogue row of the Piece keeps the own consumer beside a README change",
         ctx do
      rows = [
        Map.put(@prose_row, "applications", ["inets"]),
        Map.put(@prose_row, "install_configuration", [
          %{"line" => "config :x, y: 1", "reason" => "r"}
        ]),
        Map.put(@prose_row, "summary", "Another summary."),
        Map.put(@prose_row, "coverage", "standalone"),
        Map.delete(@prose_row, "phase"),
        Map.put(@prose_row, "manifest", "pieces/workflow/other/piece.json")
      ]

      for row <- rows do
        {root, base} = prose_tree()
        write_piece_file(root, @readme, "changed")
        write_catalogue(root, [row, @other_row])
        refute Selection.prose_only_piece?(root, base, @prose_id), inspect(row)
        assert_own(ctx, root, base, [@prose_id], [])
      end

      # Two rows for the Piece in the head.
      {root, base} = prose_tree()
      write_piece_file(root, @readme, "changed")
      write_catalogue(root, [@prose_row, @other_row, @prose_row])
      refute Selection.prose_only_piece?(root, base, @prose_id)
    end

    test "a first promotion to ready in the catalogue keeps the own consumer beside a README change",
         ctx do
      planned =
        @prose_row
        |> Map.delete("manifest")
        |> Map.merge(%{"status" => "planned", "reason" => "Not yet."})

      for base_rows <- [
            [planned, @other_row],
            [@other_row],
            [Map.put(@prose_row, "status", "planned"), @other_row]
          ] do
        {root, base} = prose_tree(:ready, base_rows)
        write_piece_file(root, @readme, "changed")
        write_catalogue(root, [@prose_row, @other_row])
        refute Selection.prose_only_piece?(root, base, @prose_id), inspect(base_rows)
        assert_own(ctx, root, base, [@prose_id], [])
      end

      # The same row on both sides, but not a ready row with this manifest.
      for row <- [
            planned,
            Map.put(@prose_row, "status", "planned"),
            Map.delete(@prose_row, "manifest")
          ] do
        {root, base} = prose_tree(:ready, [row, @other_row])
        write_piece_file(root, @readme, "changed")
        refute Selection.prose_only_piece?(root, base, @prose_id), inspect(row)
        assert_own(ctx, root, base, [@prose_id], [])
      end
    end

    test "a missing, untracked, malformed or deleted catalogue keeps the own consumer", ctx do
      # No catalogue at the base; the head adds it, untracked or committed.
      for state <- [:working, :committed] do
        {root, base} = prose_tree(:ready, :none)
        write_piece_file(root, @readme, "changed")
        write_catalogue(root, [@prose_row, @other_row])
        record_change(root, state)
        refute Selection.prose_only_piece?(root, base, @prose_id), "#{state}"
        assert {:error, _} = Selection.piece_changes(base, root)
        assert Selection.from_git(ctx.registry, base, root).new_piece_consumers == [@prose_id]
        assert {:ok, script} = Selection.changed_piece_consumers(ctx.registry, base, root)
        assert script.new_piece_consumers == [@prose_id]
      end

      for {base_rows, head} <- [
            {"not JSON", [@prose_row, @other_row]},
            {~s({"entries": {}}), [@prose_row, @other_row]},
            {:ready, "not JSON"},
            {:ready, ~s({"schema_version": 1})},
            {:ready, :deleted}
          ] do
        {root, base} = prose_tree(:ready, base_rows)
        write_piece_file(root, @readme, "changed")

        if head == :deleted,
          do: File.rm!(catalogue_path(root)),
          else: write_catalogue(root, head)

        refute Selection.prose_only_piece?(root, base, @prose_id), inspect({base_rows, head})
        assert Selection.from_git(ctx.registry, base, root).new_piece_consumers == [@prose_id]
        assert {:ok, script} = Selection.changed_piece_consumers(ctx.registry, base, root)
        assert script.new_piece_consumers == [@prose_id]
      end

      # A catalogue that is a symlink in the working tree.
      {root, base} = prose_tree()
      write_piece_file(root, @readme, "changed")
      File.rename!(catalogue_path(root), Path.join(root, "registry/target.json"))
      File.ln_s!("target.json", catalogue_path(root))
      refute Selection.prose_only_piece?(root, base, @prose_id)
    end

    test "a change of another Piece's catalogue row does not affect the Piece", ctx do
      added =
        @other_row
        |> Map.delete("manifest")
        |> Map.merge(%{"id" => "state/new-one", "status" => "planned", "reason" => "Later."})

      {root, base} = prose_tree()
      write_piece_file(root, @readme, "changed")
      write_catalogue(root, [added, Map.put(@other_row, "summary", "Changed."), @prose_row])
      assert Selection.prose_only_piece?(root, base, @prose_id)
      assert {:error, reason} = Selection.piece_changes(base, root)
      assert reason =~ "registry/catalogue.json changed outside changed pieces"
      assert Selection.from_git(ctx.registry, base, root).new_piece_consumers == []
      assert {:ok, script} = Selection.changed_piece_consumers(ctx.registry, base, root)
      assert script.new_piece_consumers == []
      assert script.prose_only_skipped == [@prose_id]
    end

    test "a number that changes only its type in piece.json keeps the own consumer", ctx do
      {root, base} = prose_tree()
      bytes = Jason.encode!(@prose_manifest)
      float = String.replace(bytes, ~s("schema_version":1,), ~s("schema_version":1.0,))
      assert float != bytes
      write_piece_file(root, "piece.json", float)
      refute Selection.prose_only_piece?(root, base, @prose_id)
      assert_own(ctx, root, base, [@prose_id], [])
    end

    test "a Git error, a bad argument or an unchanged Piece is never prose only", ctx do
      {root, base} = prose_tree()
      write_piece_file(root, @readme, "changed")
      assert Selection.prose_only_piece?(root, base, @prose_id)

      for ref <- ["", "missing-ref", "--help", nil] do
        refute Selection.prose_only_piece?(root, ref, @prose_id)
      end

      refute Selection.prose_only_piece?(Path.join(root, "missing-directory"), base, @prose_id)

      for id <- ["", "../approval", "workflow/approval/lib", "Workflow/approval", "workflow", nil] do
        refute Selection.prose_only_piece?(root, base, id)
      end

      # No change below the Piece at all.
      refute Selection.prose_only_piece?(root, base, "runtime/unit")
      assert {:error, _} = Selection.changed_piece_consumers(ctx.registry, "missing-ref", root)
    end

    test "only the prose-only own consumer is skipped beside other changes", ctx do
      {root, base} = prose_tree()
      write_piece_file(root, @readme, "changed")
      File.write!(Path.join(root, "pieces/runtime/unit/u.ex"), "changed")
      File.write!(Path.join(root, "pieces/core/port/README.md"), "changed")
      assert_own(ctx, root, base, ["runtime/unit"], [@prose_id])

      {:ok, changes} = Selection.piece_changes(base, root)
      selection = Selection.piece(ctx.registry, changes, root)
      assert "core/port" in selection.selected
      assert "pieces/workflow/approval/test" in selection.test_paths
      assert :ok = Selection.validate_piece_test_args!(selection, Selection.test_args(selection))

      # A shared path selects everything, the aggregate included; the prose-only Piece still skips its own consumer.
      File.write!(Path.join(root, "mix.exs"), "changed")
      selection = Selection.from_git(ctx.registry, base, root)
      assert_all(selection)
      assert selection.new_piece_consumers == ["runtime/unit"]
      assert selection.prose_only_skipped == [@prose_id]
    end

    test "path-only selections and a selection without a base keep every own consumer", ctx do
      {root, base} = prose_tree()
      write_piece_file(root, @readme, "changed")
      readme = "pieces/#{@prose_id}/#{@readme}"

      path_only = select(ctx.registry, [readme])
      assert path_only.new_piece_consumers == [@prose_id]
      refute Map.has_key?(path_only, :prose_only_skipped)

      {:ok, changes} = Selection.piece_changes(base, root)
      assert changes.base == base
      without_base = Selection.piece(ctx.registry, Map.delete(changes, :base), root)
      assert without_base.new_piece_consumers == [@prose_id]
      assert without_base.prose_only_skipped == []
      refute Selection.report(without_base) =~ "ELZOO OWN CONSUMER SKIPPED"
    end

    test "the full-suite script selects through the Git-backed filter and prints each skip" do
      script = File.read!("scripts/check-changed-piece-consumers.exs")
      assert script =~ "Elzoo.CheckSelection.changed_piece_consumers(registry, base)"
      assert script =~ "Elzoo.CheckSelection.prose_only_lines(selection)"
      assert script =~ ~S|Mix.raise("cannot select changed Piece consumers: #{reason}")|
      refute script =~ "for_changes"
      refute script =~ "changed_paths"
    end
  end

  # Each Git-backed caller (piece mode, affected mode, the full-suite script) runs the IDs of run and skips the IDs
  # of skip; with the skipped IDs put back, every other key equals the selection without the filter.
  defp assert_own(ctx, root, base, run, skip) do
    assert {:ok, changes} = Selection.piece_changes(base, root)
    assert {:ok, diff} = Selection.changed_paths(root, base)
    assert {:ok, script} = Selection.changed_piece_consumers(ctx.registry, base, root)
    paths_only = Selection.for_changes(ctx.registry, {:ok, diff.paths})

    pairs = [
      {Selection.piece(ctx.registry, changes, root),
       Selection.piece(ctx.registry, Map.delete(changes, :base), root)},
      {Selection.from_git(ctx.registry, base, root), paths_only},
      {script, paths_only}
    ]

    for {filtered, unfiltered} <- pairs do
      assert filtered.new_piece_consumers == run
      assert Map.get(filtered, :prose_only_skipped, []) == skip
      assert Enum.sort(run ++ skip) == unfiltered.new_piece_consumers
      keys = [:new_piece_consumers, :prose_only_skipped, :comparison]
      assert Map.drop(filtered, keys) == Map.drop(unfiltered, keys)

      args = Selection.test_args(filtered)
      report = Selection.report(filtered)

      for id <- skip do
        refute "new_piece_consumer:#{id}" in args
        assert report =~ "ELZOO OWN CONSUMER SKIPPED: #{id} (prose-only"
      end

      for id <- run do
        assert "new_piece_consumer:#{id}" in args
        refute report =~ "ELZOO OWN CONSUMER SKIPPED: #{id} "
      end
    end
  end

  # The base: the Piece (unless :absent) and a catalogue (rows :ready by default, :none for no file, a list of
  # rows, or raw bytes), committed.
  defp prose_tree(manifest \\ :ready, rows \\ :ready) do
    root = git_fixture()

    if manifest != :absent do
      write_piece(root)

      case manifest do
        :ready -> write_manifest(root, @prose_manifest)
        :none -> :ok
        bytes -> write_piece_file(root, "piece.json", bytes)
      end
    end

    case rows do
      :ready -> write_catalogue(root, [@prose_row, @other_row])
      :none -> :ok
      bytes when is_binary(bytes) -> write_catalogue(root, bytes)
      rows when is_list(rows) -> write_catalogue(root, rows)
    end

    record_change(root, :committed)
    {root, git!(root, ["rev-parse", "HEAD"]) |> String.trim()}
  end

  defp write_catalogue(root, bytes) when is_binary(bytes) do
    File.mkdir_p!(Path.join(root, "registry"))
    File.write!(catalogue_path(root), bytes)
  end

  defp write_catalogue(root, rows),
    do:
      write_catalogue(
        root,
        Jason.encode!(%{"schema_version" => 1, "entries" => rows}, pretty: true) <> "\n"
      )

  defp catalogue_path(root), do: Path.join(root, "registry/catalogue.json")

  defp write_piece(root) do
    for relative <-
          [
            @readme
            | ~w(lib/approval.ex test/approval_test.exs cure/approval.cure examples/basic.exs)
          ],
        do: write_piece_file(root, relative, "original #{relative}\n")
  end

  defp write_manifest(root, manifest),
    do: write_piece_file(root, "piece.json", Jason.encode!(manifest, pretty: true) <> "\n")

  defp write_piece_file(root, relative, bytes) do
    path = piece_path(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
  end

  defp piece_path(root, relative), do: Path.join([root, "pieces", @prose_id, relative])

  defp changed_value(value) when is_list(value), do: value ++ ["extra"]
  defp changed_value(value) when is_integer(value), do: value + 1
  defp changed_value(value) when is_binary(value), do: value <> "-changed"

  defp piece_tree(ids) do
    root = git_fixture()
    for id <- ids, do: File.mkdir_p!(Path.join([root, "pieces", id, "test"]))
    root
  end

  defp record_change(root, state) do
    if state != :working, do: git!(root, ["add", "-A"])

    if state == :committed,
      do: git!(root, ["-c", "commit.gpgsign=false", "commit", "-qm", "change"])
  end

  defp git!(root, args) do
    {output, status} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    assert status == 0, output
    output
  end
end
