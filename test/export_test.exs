defmodule Elzoo.ExportTest do
  use Elzoo.CureConsumerCase, async: false

  test "planning is read-only; copies are idempotent and carry exact hashes", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    assert File.ls!(ctx.destination) == ["mix.exs"]
    refute Map.has_key?(plan.providers, "cure")
    refute Map.has_key?(plan.files, "lib/mix/tasks/compile_cure.ex")
    :ok = Elzoo.Export.write!(plan)
    :ok = Elzoo.Export.write!(plan)
    receipt = Path.join(ctx.destination, plan.receipt) |> File.read!() |> Jason.decode!()
    assert receipt["providers"]["jason"]["version"] == "1.4.5"

    for {relative, expected} <- receipt["sha256"] do
      actual =
        Path.join(ctx.destination, relative)
        |> File.read!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      assert actual == expected
    end

    assert File.read!(Path.join(ctx.destination, "mix.exs")) == project([], false)
  end

  test "install guidance separates compiler lifecycle from tested library versions", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["integration/cure-json"], ctx.destination)
    instructions = plan.files[plan.instructions]
    assert instructions =~ "runtime: false"
    assert instructions =~ "208248063d64e621782cd26dd30698ee42850a89"
    assert instructions =~ ~s({:jason, "~> 1.4.5"})
    assert instructions =~ "not evidence for untested releases"
    receipt = Jason.decode!(plan.files[plan.receipt])
    assert receipt["providers"]["jason"]["version"] == "1.4.5"
  end

  test "install guidance emits provider runtime policy while retaining the default", ctx do
    erlexec = Elzoo.Export.plan!(ctx.registry, ["runtime/os-isolation"], ctx.destination)
    erlexec_instructions = erlexec.files[erlexec.instructions]

    assert erlexec_instructions =~ ~s({:erlexec, "~> 2.6.0", runtime: false})

    jason = Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    jason_instructions = jason.files[jason.instructions]

    assert jason_instructions =~ ~s({:jason, "~> 1.4.5"})
    refute jason_instructions =~ ~s({:jason, "~> 1.4.5", runtime: false})
  end

  test "install guidance retains explicit compile and app flags", ctx do
    registry =
      put_in(ctx.registry, [:entries, "integration/json", "providers"], ["lua_source"])

    plan = Elzoo.Export.plan!(registry, ["integration/json"], ctx.destination)
    provider = registry.providers["lua_source"]

    assert plan.files[plan.instructions] =~
             ~s({:lua_source, git: "#{provider["url"]}", ref: "#{provider["revision"]}", compile: false, app: false})

    refute plan.files[plan.instructions] =~ "depth:"
    assert Jason.decode!(plan.files[plan.receipt])["providers"]["lua_source"] == provider

    ordinary = Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    refute ordinary.files[ordinary.instructions] =~ "lua_source"

    hex = put_in(ctx.registry, [:providers, "jason", "compile"], false)
    hex = put_in(hex, [:providers, "jason", "app"], false)
    hex_plan = Elzoo.Export.plan!(hex, ["integration/json"], ctx.destination)

    assert hex_plan.files[hex_plan.instructions] =~
             ~s({:jason, "~> 1.4.5", compile: false, app: false})

    for flags <- [%{}, %{"compile" => true}, %{"app" => false}] do
      changed =
        put_in(
          registry,
          [:providers, "lua_source"],
          Map.merge(Map.drop(provider, ~w(compile app)), flags)
        )

      rendered = Elzoo.Export.plan!(changed, ["integration/json"], ctx.destination)
      text = rendered.files[rendered.instructions]
      assert text =~ "depth: 1"
      for {option, value} <- flags, do: assert(text =~ "#{option}: #{value}")
    end
  end

  test "a conflict found late in the selection writes nothing", ctx do
    file = Path.join(ctx.destination, "test/elzoo/json_recipe_test.exs")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "application-owned changes")

    assert_raise ArgumentError, ~r/refusing to overwrite/, fn ->
      Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    end

    refute File.exists?(Path.join(ctx.destination, ".elzoo"))
    refute File.exists?(Path.join(ctx.destination, "licenses"))
    assert File.read!(file) == "application-owned changes"
  end

  test "destination symlinks and changes after planning are refused", ctx do
    outside = Path.join(ctx.destination, "outside")
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(ctx.destination, "lib"))

    assert_raise ArgumentError, ~r/destination symlink/, fn ->
      Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    end

    File.rm!(Path.join(ctx.destination, "lib"))
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    source = Path.join(ctx.destination, "lib/elzoo/unit.ex")
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "new application changes")
    assert_raise ArgumentError, ~r/refusing to overwrite/, fn -> Elzoo.Export.write!(plan) end
    refute File.exists?(Path.join(ctx.destination, ".elzoo"))
  end

  test "replacing the destination root with a symlink invalidates a plan", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    moved = ctx.destination <> "-moved"
    File.rename!(ctx.destination, moved)
    on_exit(fn -> File.rm_rf!(moved) end)
    File.ln_s!(moved, ctx.destination)
    assert_raise ArgumentError, ~r/destination must remain/, fn -> Elzoo.Export.write!(plan) end
    refute File.exists?(Path.join(moved, ".elzoo"))
  end

  @tag timeout: 120_000
  test "an OTP-only piece runs in a normal independent Mix project", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    Elzoo.Export.write!(plan)
    File.write!(Path.join(ctx.destination, "test/test_helper.exs"), "ExUnit.start()\n")

    {output, status} =
      timed("consumer=runtime/unit consumer_mix_test", fn ->
        System.cmd("mix", ["test"],
          cd: ctx.destination,
          stderr_to_stdout: true,
          env: [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
        )
      end)

    assert status == 0, output
    assert output =~ "1 passed"
  end

  # The aggregate consumer runs every ready bundle's own tests plus copy/compile.
  # It grows with each ready Piece: 125.2 s locally on 2026-11-06; 493.6 s locally
  # on 2026-11-07 (PR #59 head 4fdc8ad), where 360 s timed out twice on machine A CI.
  # ELZ-253 / #571: the complete outer budget includes export, child compilation/tests and
  # post-child checks. Local child work reached ~1,265 s; hosted child work took ~946 s.
  # ELZ-343 / #814: 2,700 s. Hosted fast runners took 964 s at 114 ready Pieces (2026-11-20) and
  # 1,079-1,085 s at 137 (2026-11-22): ~5 s per Piece, ~19 s per Piece from 133 to 137. Slow hosted
  # runners took up to 1.32x (1,291 s at 126, 1,374 s at 136) and a local 4-CPU orb 1.29-1.36x
  # (1,391 and 1,471 s at 137). 20 more Pieces at 20 s each, at 1.36x: ~2,020 s, ~680 s below this limit; a measured
  # margin, not a worst-case guarantee. The inner run is ~75% sync (137 of 195 copied modules are
  # `async: false`) and uses about one core; running them at once would split this consumer, a
  # separate decision.
  # ELZ-073: the aggregate consumer's inner limit, named so that the part test below can assert it.
  @aggregate_inner_timeout 300_000
  def aggregate_inner_timeout, do: @aggregate_inner_timeout

  @tag timeout: 2_700_000
  @tag :aggregate_consumer
  test "all selected sources compile and run outside Elzoo with only upstream code paths", ctx do
    ids =
      ctx.registry.entries
      |> Map.values()
      |> Enum.filter(&(&1["status"] == "ready"))
      |> Enum.map(& &1["id"])

    # Inner tests share one consumer with every ready Piece, so Cure reads every
    # copied source root: one inner test hit the default 60 s on machine A CI
    # (PR #59 run 42327909118). 5x default for this consumer only (ELZ-037).
    assert_cure_consumer(ctx, ids, inner_timeout: @aggregate_inner_timeout)
  end

  # ELZ-152: the first step of the aggregate consumer above, alone: the plan of every ready Piece into one
  # destination. No write, no compile, no inner test run. When two Pieces disagree on a target or on a
  # setting, `Elzoo.Export.plan!` raises and its message is the failure. No aggregate or consumer tag: the
  # small gate and the root-b part run it.
  test "every ready Piece plans into one destination", ctx do
    ids = for {id, %{"status" => "ready"}} <- ctx.registry.entries, do: id
    plan = Elzoo.Export.plan!(ctx.registry, ids, ctx.destination)
    assert Enum.sort(Enum.map(plan.pieces, & &1["id"])) == Enum.sort(ids)
    assert File.ls!(ctx.destination) == ["mix.exs"]
  end

  # ELZ-153: one copied consumer for each ready ID that has no per-ID consumer in the inventory
  # (`Elzoo.CheckSelection.consumer_ids/0`). The closure is planned, written and compiled as for every
  # consumer; the inner run takes only the test files of the ID itself. test/test_helper.exs excludes the
  # tag, so the full check and its five parts never run these tests; `mix check --piece` and
  # `mix check --affected` include the tag for every changed ready ID (ELZ-463: also one that was ready at
  # the base). In sequence, here: the closure of such an ID can
  # need the PostgreSQL database.
  # The limit (owner decision on issue #328, 2026-11-13): 300 s on these tests only, the value that ELZ-062
  # set for `assembly/durable-job`. Rule of the task: the largest measured total decides; at most 80 s keeps
  # the default limit, more than 80 s and at most 200 s gives 300 s. Measured on a developer host, three
  # runs each, one at a time (not evidence of the hosted time): `assembly/run-engine` 90.5, 90.7 and
  # 90.0 s; `assembly/http-job` 58.4, 57.4 and 58.2 s; `workflow/agent-loop` 21.3, 21.3 and 22.5 s;
  # `integration/ai-token-count` 19.1, 19.8 and 20.1 s; `workflow/context-compaction` 14.1, 14.7 and
  # 14.8 s. The largest, 90.7 s, is above 80 s. The other 61 IDs outside the inventory are not measured.
  # ELZ-463 (#1302): an ID with an entry in `Elzoo.CheckSelection.own_consumer_limits/0` takes that limit;
  # the table, its rule and its measurements are in lib/elzoo/check_selection.ex.
  for {id, %{"status" => "ready"}} <- Enum.sort(Elzoo.Registry.load!().entries),
      id not in Elzoo.CheckSelection.consumer_ids() do
    @tag timeout: Elzoo.CheckSelection.own_consumer_limit(id)
    @tag new_piece_consumer: id
    test "#{id} runs its own tests in a copied consumer of its own (small gate, changed Piece)",
         ctx do
      assert_cure_consumer(ctx, [unquote(id)], only_tests_of: unquote(id))
    end
  end

  # PostgreSQL consumers share one disposable CI database: in sequence, here. The
  # database-free consumers run from test/consumer_group_{a,b,c}_test.exs (ELZ-049).
  # ELZ-062 (owner approval 2026-11-08, time limit only): `assembly/durable-job` alone gets 300 s. It exceeded
  # the 120 s default on the slow VPS runner in runs 42484236992 and 42492726966. Measured under the full suite with
  # the limits raised (branch measure/ELZ-062): 77.6 s on the first fast runner (run 42500718766), 91.3 s on
  # the second fast runner (42497402091) and 128.7 s on the slow VPS runner (42497486307); earlier
  # full runs on the fast runners took 71.2 s and 83.4 s (consumer totals); on the GitHub-hosted runner (ubuntu-24.04, run
  # 42522317222, job 128858289534) it took 79.0 s, 66 percent of the 120 s default. 300 s is 2.3 times the slowest
  # measured time. The other two PostgreSQL consumers keep 120 s (integration/sql 18.8, 26.1 and 52.8 s; integration/jobs
  # 13.9, 17.0 and 37.6 s on the same three machines).
  @durable_job_id "assembly/durable-job"
  Elzoo.CureConsumerCase.consumer_tests(
    Elzoo.CureConsumerCase.postgres_consumer_ids() -- [@durable_job_id]
  )

  Elzoo.CureConsumerCase.consumer_tests([@durable_job_id], timeout: 300_000)

  test "affected selection only filters the existing consumer tests", ctx do
    selection =
      Elzoo.CheckSelection.for_changes(
        ctx.registry,
        {:ok, ["pieces/delivery/transformation/README.md"]}
      )

    assert selection.selected == ["assembly/request-route-retry", "delivery/transformation"]
    refute selection.aggregate
    assert selection.uncovered == []

    uncovered =
      Elzoo.CheckSelection.for_changes(
        ctx.registry,
        {:ok, ["pieces/workflow/approval/README.md"]}
      )

    assert uncovered.selected == []
    assert uncovered.aggregate
    assert "workflow/approval" in uncovered.uncovered
    assert uncovered.uncovered == uncovered.affected
    # Per-ID consumers live in four modules since ELZ-049. Count them together; the inventory is
    # unchanged. A targeted run of this file alone cannot see the other modules.
    for module <- Elzoo.CureConsumerCase.consumer_test_modules() do
      assert Code.ensure_loaded?(module),
             "#{inspect(module)} is not loaded; run the whole suite or include its file"
    end

    tests =
      Enum.flat_map(Elzoo.CureConsumerCase.consumer_test_modules(), & &1.__ex_unit__().tests)

    per_id = Enum.filter(tests, &Map.has_key?(&1.tags, :consumer_id))
    aggregate = Enum.filter(tests, &Map.has_key?(&1.tags, :aggregate_consumer))
    assert length(per_id) == 28
    assert length(aggregate) == 1

    # The per-test limits are part of the measured layout: 240 s for the concurrent groups, 120 s for the
    # sequential PostgreSQL consumers except `assembly/durable-job` with 300 s (ELZ-062).
    for test <- per_id do
      expected =
        cond do
          test.module != __MODULE__ -> Elzoo.CureConsumerCase.concurrent_timeout()
          test.tags.consumer_id == "assembly/durable-job" -> 300_000
          true -> 120_000
        end

      assert test.tags.timeout == expected, "#{test.tags.consumer_id} in #{inspect(test.module)}"
    end

    groups = Elzoo.CureConsumerCase.database_free_groups()
    database_free = Enum.flat_map([:a, :b, :c], &Map.fetch!(groups, &1))

    assert Enum.sort(database_free ++ Elzoo.CureConsumerCase.postgres_consumer_ids()) ==
             Enum.sort(Elzoo.CheckSelection.consumer_ids())

    for id <- database_free,
        entry <- Elzoo.Registry.select!(ctx.registry, [id]),
        provider <- Map.get(entry, "providers", []) do
      refute provider in Elzoo.CureConsumerCase.postgres_providers(),
             "#{id} copies #{entry["id"]}, which needs #{provider}; it cannot run concurrently"
    end

    assert Enum.sort(Enum.map(per_id, & &1.tags.consumer_id)) ==
             Enum.sort(Elzoo.CheckSelection.consumer_ids())

    for test <- per_id do
      assert test.name ==
               String.to_atom(
                 "test #{test.tags.consumer_id} carries its own checks into an independent consumer"
               )
    end

    {opts, [], []} =
      OptionParser.parse(Elzoo.CheckSelection.test_args(selection),
        strict: [exclude: :keep, warnings_as_errors: :boolean]
      )

    filters = opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()
    remaining = Enum.filter(tests, &(ExUnit.Filters.eval([], filters, &1.tags, tests) == :ok))
    assert length(remaining) == length(tests) - 27

    assert Enum.any?(remaining, fn test ->
             test.name == :"test an OTP-only piece runs in a normal independent Mix project"
           end)

    for test <- tests -- (per_id ++ aggregate) do
      assert test in remaining
    end
  end

  # ELZ-129: CI can run the full check as five parts at the same time (`mix check --part ...`). The
  # parts must be disjoint and must together run exactly the tests of the full check, and the limits of
  # the consumers must travel with their tests.
  test "the five parts partition the suite and every consumer limit is kept (ELZ-129)" do
    for module <- Elzoo.CureConsumerCase.consumer_test_modules() do
      assert Code.ensure_loaded?(module),
             "#{inspect(module)} is not loaded; run the whole suite or include its file"
    end

    # Every test module of the loaded suite, not only the consumer modules: a test of any module that
    # carries a consumer tag must also land in exactly one part (review of PR #144, should-fix 2).
    suite_modules =
      for {module, _} <- :code.all_loaded(), function_exported?(module, :__ex_unit__, 0), do: module

    tests = Enum.flat_map(suite_modules, & &1.__ex_unit__().tests)

    postgres = Elzoo.CheckSelection.postgres_consumer_ids()
    assert Enum.sort(postgres) == Enum.sort(Elzoo.CureConsumerCase.postgres_consumer_ids())

    assert Elzoo.CheckSelection.parts() == [
             "root-a",
             "root-b",
             "aggregate",
             "consumers-db",
             "consumers"
           ]

    # `mix test --only X` is `include: X` plus `exclude: [:test]` (an include wins over an exclude).
    # Parse the actual CLI arguments once per part; file exclusions must not narrow file loading.
    filters =
      Map.new(Elzoo.CheckSelection.parts(), fn part ->
        {opts, [], []} =
          OptionParser.parse(Elzoo.CheckSelection.test_args(Elzoo.CheckSelection.part(part)),
            strict: [only: :keep, exclude: :keep, warnings_as_errors: :boolean]
          )

        include = opts |> Keyword.get_values(:only) |> ExUnit.Filters.parse()
        exclude = opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()
        {part, {include, exclude ++ if(include == [], do: [], else: [:test])}}
      end)

    selects? = fn part, test ->
      {include, exclude} = Map.fetch!(filters, part)
      # The runner adds the test name under `:test` before it evaluates the filters.
      tags = Map.put(test.tags, :test, test.name)
      ExUnit.Filters.eval(include, exclude, tags, [test]) == :ok
    end

    for test <- tests do
      expected =
        cond do
          Map.has_key?(test.tags, :aggregate_consumer) -> [["aggregate"]]
          test.tags[:consumer_id] in postgres -> [["consumers-db"]]
          Map.has_key?(test.tags, :consumer_id) -> [["consumers"]]
          true -> [["root-a"], ["root-b"]]
        end

      actual = Enum.filter(Elzoo.CheckSelection.parts(), &selects?.(&1, test))

      assert actual in expected,
             "#{inspect({test.module, test.name})} must be in exactly one of #{inspect(expected)}, it is in #{inspect(actual)}"
    end

    per_part = fn part -> Enum.filter(tests, &selects?.(part, &1)) end
    assert length(per_part.("aggregate")) == 1
    assert length(per_part.("consumers-db")) == length(postgres)
    assert length(per_part.("consumers-db")) == 5
    assert length(per_part.("consumers")) == 23

    assert length(per_part.("consumers")) ==
             length(Elzoo.CheckSelection.consumer_ids()) - length(postgres)

    assert per_part.("root-a") != []
    assert per_part.("root-b") != []

    assert length(per_part.("root-a")) + length(per_part.("root-b")) ==
             length(tests) - 1 - length(Elzoo.CheckSelection.consumer_ids())

    # Limits that the split must not lose: the aggregate consumer (the selection test above counts it but
    # does not assert its limits) and the per-ID limits are asserted by the test above.
    [aggregate] = Enum.filter(tests, &Map.has_key?(&1.tags, :aggregate_consumer))
    assert aggregate.tags.timeout == 2_700_000
    assert Elzoo.ExportTest.aggregate_inner_timeout() == 300_000
  end

  # ELZ-153: the partition test above reads the command-line filters only. This test adds the default
  # exclusion of test/test_helper.exs, read from the configuration of this run.
  test "only the small gate and affected mode run the consumer of a changed Piece that has none (ELZ-153, ELZ-463)",
       ctx do
    own = Enum.filter(__MODULE__.__ex_unit__().tests, &Map.has_key?(&1.tags, :new_piece_consumer))

    without = Elzoo.CheckSelection.full(ctx.registry).without_consumer
    assert without != []
    assert Enum.sort(Enum.map(own, & &1.tags.new_piece_consumer)) == without

    # No tag of a part of the full check. The limit of ELZ-153 is on these tests and on no other test.
    for test <- own do
      for tag <- [:consumer_id, :aggregate_consumer] do
        refute Map.has_key?(test.tags, tag), "#{test.tags.new_piece_consumer} has the tag #{tag}"
      end

      assert test.tags.timeout ==
               Elzoo.CheckSelection.own_consumer_limit(test.tags.new_piece_consumer)
    end

    default = Enum.filter(ExUnit.configuration()[:exclude], &(&1 == :new_piece_consumer))
    assert default == [:new_piece_consumer]

    # The IDs whose consumer test a selection runs: its `mix test` filters plus the default exclusion.
    runs = fn selection ->
      {opts, _paths, []} =
        OptionParser.parse(Elzoo.CheckSelection.test_args(selection),
          strict: [only: :keep, include: :keep, exclude: :keep, warnings_as_errors: :boolean]
        )

      [only, include, exclude] =
        for key <- [:only, :include, :exclude],
            do: opts |> Keyword.get_values(key) |> ExUnit.Filters.parse()

      exclude = exclude ++ default ++ if(only == [], do: [], else: [:test])

      Enum.sort(
        for test <- own,
            tags = Map.put(test.tags, :test, test.name),
            ExUnit.Filters.eval(only ++ include, exclude, tags, [test]) == :ok,
            do: test.tags.new_piece_consumer
      )
    end

    [id, other | _] = without
    change = {:ok, ["pieces/#{id}/piece.json"]}

    no_base =
      [Elzoo.CheckSelection.full(ctx.registry)] ++
        Enum.map(Elzoo.CheckSelection.parts(), &Elzoo.CheckSelection.part/1)

    for selection <- no_base, do: assert(runs.(selection) == [], inspect(selection.mode))

    # ELZ-463: affected mode runs the consumer of each changed ready ID of its diff, also beside a shared path.
    assert runs.(Elzoo.CheckSelection.for_changes(ctx.registry, change)) == [id]
    shared = {:ok, ["mix.exs", "pieces/#{id}/piece.json"]}
    assert runs.(Elzoo.CheckSelection.for_changes(ctx.registry, shared)) == [id]

    piece = &Elzoo.CheckSelection.piece(ctx.registry, %{pieces: &1, added: &2})
    assert runs.(piece.([id], [id])) == [id]
    assert runs.(piece.([other, id], [other, id])) == [id, other]

    # ELZ-463: a changed Piece that was ready at the base gets one too.
    assert runs.(piece.([other, id], [id])) == [id, other]
    assert runs.(piece.([id], [])) == [id]

    # An ID of the inventory and a directory that is not a ready ID get none, and neither does a dependant.
    added = ["core/port", "family/not-a-ready-id"]
    inventory = piece.(added, added)
    assert inventory.affected -- Elzoo.CheckSelection.consumer_ids() != []
    assert runs.(inventory) == []
  end

  # ELZ-463 (#1302): every own-consumer limit covers the longest test limit its Piece declares; an ID outside
  # the table declares none above the default and no test without a bound; a table limit is the one the rule
  # gives from its measured total, and at most the cap.
  test "every own-consumer limit covers the longest test limit its Piece declares (ELZ-463)", ctx do
    alias Elzoo.CheckSelection, as: S
    table = S.own_consumer_limits()

    evidence =
      "a table entry in Elzoo.CheckSelection needs the own-consumer total measured alone without a limit " <>
        "(`mix test test/export_test.exs --trace --include new_piece_consumer:<ID> --only " <>
        "new_piece_consumer:<ID>`), with the commit and the host's load, recorded in the comment above the table"

    # A literal integer, a module attribute of the same file holding one, or the file's `@default_limit_ms`
    # for a limit chosen by an environment variable; anything else, and `:infinity`, is no bound declared.
    declared = fn id ->
      entry = ctx.registry.entries[id]

      for file <- entry["files"],
          String.starts_with?(file, "test/") and String.ends_with?(file, ".exs"),
          source = File.read!(Path.join(entry["directory"], file)),
          [_, value] <- Regex.scan(~r/@(?:module)?tag timeout: ([^\n]+)/, source) do
        attribute = fn name ->
          case Regex.run(~r/^\s*@#{name} ([0-9_]+)\s*$/m, source) do
            [_, digits] -> String.to_integer(String.replace(digits, "_", ""))
            _ -> nil
          end
        end

        value = String.trim(value)

        limit =
          cond do
            value =~ ~r/^[0-9_]+$/ -> String.to_integer(String.replace(value, "_", ""))
            value =~ ~r/^@[a-z_]+$/ -> attribute.(String.trim_leading(value, "@"))
            true -> attribute.("default_limit_ms")
          end

        {file, limit || :no_bound}
      end
    end

    own =
      for {id, %{"status" => "ready"}} <- ctx.registry.entries,
          id not in S.consumer_ids(),
          do: id

    for id <- Map.keys(table) do
      assert id in own, "#{id} is in the limit table but is not a ready ID outside the inventory"
    end

    for id <- own do
      limits = declared.(id)

      case table do
        %{^id => %{total_ms: total, limit_ms: limit}} ->
          longest =
            limits |> Enum.map(&elem(&1, 1)) |> Enum.filter(&is_integer/1) |> Enum.max(fn -> 0 end)

          assert limit == S.own_consumer_rule(longest, total),
                 "#{id}: the table limit #{limit} ms is not the rule's #{S.own_consumer_rule(longest, total)} ms " <>
                   "from its measured total #{total} ms and longest declared limit #{longest} ms; #{evidence}"

          assert limit <= S.own_consumer_cap_ms(), "#{id}: #{limit} ms is above the cap"

        _ ->
          for {file, value} <- limits do
            assert value != :no_bound,
                   "#{id}: #{file} declares a test without a bound, so only the own-consumer limit bounds it; " <>
                     evidence

            assert value <= S.own_consumer_default_ms(),
                   "#{id}: #{file} declares a test limit of #{value} ms, longer than the default own-consumer " <>
                     "limit of #{S.own_consumer_default_ms()} ms; #{evidence}"
          end
      end
    end
  end
end
