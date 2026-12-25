# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckedCommandCopySupportTest do
  use ExUnit.Case, async: false

  @root File.cwd!()
  @piece_id "assembly/checked-command"
  @checked_helper "test/support/checked_command_test_helper.exs"
  @source_checked_helper "pieces/assembly/checked-command/" <> @checked_helper
  @checked_tests [
    {"test/elzoo/checked_command_test.exs", Elzoo.CheckedCommandTest},
    {"test/elzoo/checked_command_ten_thousand_ops_test.exs",
     Elzoo.CheckedCommandTenThousandOpsTest},
    {"test/elzoo/checked_command_approval_checkpoint_test.exs",
     Elzoo.CheckedCommandApprovalCheckpointTest},
    {"test/elzoo/checked_command_pending_approval_postgres_test.exs",
     Elzoo.CheckedCommandPendingApprovalPostgresTest}
  ]
  @sql_helper "test/support/durable_log_postgres_test_helper.exs"
  @source_sql_helper "pieces/integration/sql/test/support/durable_log_postgres_test_helper.exs"
  @probe_sentinel "sql-test-support-sentinel"
  # Keep the established coverage floor; additions need no root-test count update.
  @minimum_postgres_cases 39

  test "the exported CheckedCommand test keeps real SQL support in either load order" do
    destination = consumer_destination!()
    on_exit(fn -> File.rm_rf!(destination) end)

    plan =
      @root
      |> Elzoo.Registry.load!()
      |> Elzoo.Export.plan!([@piece_id], destination)

    assert Enum.any?(plan.pieces, &(&1["id"] == "integration/sql"))
    assert Map.has_key?(plan.files, @sql_helper)
    assert Map.has_key?(plan.files, @checked_helper)

    for {checked_test, _module} <- @checked_tests do
      assert Map.has_key?(plan.files, checked_test)
    end

    assert :ok = Elzoo.Export.write!(plan)

    sql_helper = Path.join(destination, @sql_helper)
    checked_helper = Path.join(destination, @checked_helper)

    copied_tests =
      Enum.map(@checked_tests, fn {path, mod} -> {Path.join(destination, path), mod} end)

    source_tests =
      Enum.map(@checked_tests, fn {path, mod} ->
        {Path.join(@root, "pieces/assembly/checked-command/" <> path), mod}
      end)

    assert File.regular?(sql_helper)
    assert File.regular?(checked_helper)

    assert Path.expand("durable_log_postgres_test_helper.exs", Path.dirname(checked_helper)) ==
             sql_helper

    for {checked_test, _module} <- copied_tests do
      assert File.regular?(checked_test)

      assert Path.expand("../support/checked_command_test_helper.exs", Path.dirname(checked_test)) ==
               checked_helper
    end

    expected =
      postgres_inventory!(
        destination,
        :support_first,
        source_tests,
        Path.join(@root, @source_sql_helper)
      )

    for order <- [:support_first, :checked_test_first] do
      assert postgres_inventory!(destination, order, copied_tests, sql_helper) == expected
    end
  end

  test "missing copied SQL support fails closed without replacing loaded support" do
    destination = consumer_destination!()
    on_exit(fn -> File.rm_rf!(destination) end)
    checked_helper = Path.join(destination, @checked_helper)
    File.mkdir_p!(Path.dirname(checked_helper))
    File.cp!(Path.join(@root, @source_checked_helper), checked_helper)

    copied_tests =
      Enum.map(@checked_tests, fn {path, _mod} ->
        target = Path.join(destination, path)
        File.mkdir_p!(Path.dirname(target))
        File.cp!(Path.join(@root, "pieces/assembly/checked-command/" <> path), target)
        target
      end)

    output =
      run_child!(
        destination,
        missing_support_script(copied_tests, Path.join(@root, @source_sql_helper))
      )

    assert output =~ "MISSING_SUPPORT_FAILS_CLOSED=true"
    assert output =~ "REAL_SHARED_HELPER_PRESERVED=true"
  end

  defp consumer_destination! do
    destination = Elzoo.CureConsumerCase.create_destination!()
    File.write!(Path.join(destination, "mix.exs"), Elzoo.CureConsumerCase.project([], false))
    destination
  end

  defp run_child!(destination, script) do
    compiled_libs = Path.join([@root, "_build", "test", "lib"])

    paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.map(&Path.expand(&1, @root))
      |> Enum.filter(fn path ->
        Path.basename(path) == "ebin" and Path.dirname(Path.dirname(path)) == compiled_libs
      end)
      |> Enum.sort()

    args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]

    {output, status} =
      System.cmd("elixir", args,
        cd: destination,
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
      )

    assert status == 0, output
    output
  end

  defp postgres_inventory!(destination, order, checked_tests, sql_helper) do
    output = run_child!(destination, support_order_script(order, checked_tests, sql_helper))

    assert output =~ "REAL_SHARED_HELPER=true"

    assert [inventory] =
             output
             |> String.split("\n")
             |> Enum.filter(&String.starts_with?(&1, "POSTGRES_CASES="))

    inventory
  end

  defp support_order_script(order, checked_tests, sql_helper) do
    test_requires =
      Enum.map_join(checked_tests, "\n", fn {path, _mod} ->
        "Code.require_file(#{inspect(path)})"
      end)

    modules = Enum.map(checked_tests, &elem(&1, 1))

    loads =
      case order do
        :support_first ->
          "Code.require_file(#{inspect(sql_helper)})\n#{test_requires}"

        :checked_test_first ->
          "#{test_requires}\nCode.require_file(#{inspect(sql_helper)})"
      end

    """
    System.put_env("ELZOO_TEST_DATABASE_URL", #{@probe_sentinel |> inspect()})
    ExUnit.start(autorun: false, seed: 0)
    #{loads}

    tests = Enum.flat_map(#{inspect(modules)}, & &1.__ex_unit__().tests)
    postgres_tests = Enum.filter(tests, &Map.get(&1.tags, :postgres, false))
    enabled = postgres_tests != [] and Enum.all?(postgres_tests, &(not Map.get(&1.tags, :skip, false)))

    unless Elzoo.DurableLog.PostgresHarness.database_url!() == System.get_env("ELZOO_TEST_DATABASE_URL") and
             Elzoo.DurableLog.TestRepo.__adapter__() == Ecto.Adapters.Postgres and
             length(postgres_tests) >= #{@minimum_postgres_cases} and enabled do
      raise "copied SQL support was replaced or PostgreSQL cases were disabled"
    end

    IO.puts("REAL_SHARED_HELPER=true")
    names = postgres_tests |> Enum.map(& &1.name) |> Enum.sort()
    IO.puts("POSTGRES_CASES=\#{inspect(names, limit: :infinity, printable_limit: :infinity, width: :infinity)} ENABLED=\#{enabled}")
    """
  end

  defp missing_support_script(checked_tests, source_sql_helper) do
    """
    System.put_env("ELZOO_TEST_DATABASE_URL", #{@probe_sentinel |> inspect()})
    ExUnit.start(autorun: false, seed: 0)
    Code.require_file(#{inspect(source_sql_helper)})

    for checked_test <- #{inspect(checked_tests)} do
      try do
        Code.require_file(checked_test)
        raise "missing SQL support did not fail closed for \#{checked_test}"
      rescue
        error in RuntimeError ->
          unless String.contains?(error.message, "CheckedCommand PostgreSQL test support is unavailable"),
            do: reraise(error, __STACKTRACE__)
      end
    end

    unless Elzoo.DurableLog.PostgresHarness.database_url!() == System.get_env("ELZOO_TEST_DATABASE_URL") and
             Elzoo.DurableLog.TestRepo.__adapter__() == Ecto.Adapters.Postgres do
      raise "missing support replaced the shared SQL helper"
    end

    IO.puts("MISSING_SUPPORT_FAILS_CLOSED=true")
    IO.puts("REAL_SHARED_HELPER_PRESERVED=true")
    """
  end
end
