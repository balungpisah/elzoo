# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/checked_command_test_helper.exs", __DIR__)

defmodule Elzoo.CheckedCommandApprovalCheckpointTest do
  use ExUnit.Case, async: false

  import Elzoo.CheckedCommandTest.Support

  alias Elzoo.CheckedCommand

  @sql_helper Elzoo.CheckedCommandTest.Support.sql_helper()
  @hash Elzoo.CheckedCommandTest.Support.hash()
  @port Elzoo.CheckedCommandTest.Support.port()
  @limits Elzoo.CheckedCommandTest.Support.limits()

  setup_all do
    setup_repo!()
  end

  setup do
    setup_postgres!()
  end

  defp exercise_cold_beam_postgres(ctx) do
    store = probe_postgres(ctx)
    descriptor = %{window_ms: 1_000, max_skew_ms: 10, checkpoint_rows: 1_024, outbox: "notify"}
    handle = scenario_handle(store, descriptor)

    assert {:approval_pending, %{key: pending_key}} = ask(handle, "cold-pending", "r-1", 0, 1_000)
    assert {:approval_pending, %{key: rel_key}} = ask(handle, "cold-released", "r-2", 0, 1_000)
    assert {:completed, %{revision: 1}} = approve(handle, "cold-released", rel_key, "r-2", 1_000)
    assert [_] = ack_all(store)

    assert {:ok, %{checkpoint: 3, low_water: 3}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_000)

    paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.uniq()

    script = """
    Enum.each([:logger, :telemetry, :decimal, :db_connection, :postgrex, :ecto, :ecto_sql, :jason, :cure], fn app ->
      _ = Application.ensure_all_started(app)
    end)

    Code.require_file(#{inspect(@sql_helper)})

    if Code.loaded?(Elzoo.Approval) or Code.loaded?(:"Cure.Elzoo.Approval") do
      raise "Elzoo.Approval was already loaded before cold checkpoint recovery"
    end

    {:ok, _repo} =
      Elzoo.DurableLog.TestRepo.start_link(
        url: Elzoo.DurableLog.PostgresHarness.database_url!(),
        pool_size: 2,
        log: false
      )

    fold = %{
      initial: %{},
      kinds: %{
        "checked_command" => :state_bearing,
        "checked_command_maintenance" => :state_bearing
      },
      versions: [1, 2],
      destinations: ["notify"],
      reduce: fn model, _sequence, _kind, _payload -> model end
    }

    limits = %{max_record_bytes: 1_048_576, max_batch_size: 1, max_checkpoint_bytes: 2_097_152}
    store = Elzoo.DurableLog.Postgres.store(Elzoo.DurableLog.TestRepo, prefix: #{inspect(ctx.prefix)}, fold: fold, limits: limits)

    {:ok, schema} = Elzoo.PayloadSchema.build(#{inspect(@port)}, %{})
    writes = [%{target: "r-2", field: "state", value: {:text, "after"}}]
    prepare = fn _snapshot, _request, _facts -> {:ok, writes, {:record, [{"accepted", true}]}} end
    gate = fn _frame, _ctx -> :allow end

    descriptor = %{
      id: "checked/write",
      version: 1,
      content_hash: #{inspect(@hash)},
      effect_class: "publish",
      port: #{inspect(@port)},
      schema: schema,
      prepare: prepare,
      gate: %{call: gate},
      approval: %{verifiers: ["command-reviewer"], max_age: 60_000},
      outbox: "notify",
      window_ms: 1_000,
      max_skew_ms: 10,
      checkpoint_rows: 1_024
    }

    {:ok, handle} = Elzoo.CheckedCommand.new(store, descriptor)
    scope = %{tenant: "tenant-1", actor: "actor-1"}
    expected_pending = #{inspect(pending_key)}
    {:approval_pending, %{key: ^expected_pending}} = Elzoo.CheckedCommand.result(handle, scope, {"tenant-1", "actor-1", "cold-pending"})
    {:completed, %{revision: 1}} = Elzoo.CheckedCommand.result(handle, scope, {"tenant-1", "actor-1", "cold-released"})
    {:ok, %{revision: 1}} = Elzoo.CheckedCommand.resource(handle, %{tenant: "tenant-1", actor: "actor-1", resources: ["r-2"]}, "r-2")

    {:ok, policy} = Elzoo.Authorization.validate_policy(#{inspect(policy())})

    exec_ctx = %{
      tenant: "tenant-1",
      actor: "actor-1",
      policy: policy,
      own: writes,
      parent: :none,
      facts: {:record, [{"region", {:text, "west"}}]},
      now: 1_000
    }

    exec_req = %{
      operation_id: "cold-after",
      resource: "r-2",
      expected_revision: 1,
      issued_at_ms: 1_000,
      payload: %{"value" => "after"}
    }

    {:completed, %{revision: 2}} = Elzoo.CheckedCommand.execute(handle, exec_ctx, exec_req)
    IO.puts("COLD_RECOVERY_OK=true")
    """

    args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]

    {output, status} =
      System.cmd("elixir", args,
        cd: File.cwd!(),
        stderr_to_stdout: true,
        env: [{"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
      )

    assert status == 0, output
    assert output =~ "COLD_RECOVERY_OK=true"
  end

  @tag timeout: 600_000
  test "Memory: 65,535 pending ASKs leave room to release and refuse the 65,536th" do
    exercise_pending_approval_room(probe_memory(%{@limits | max_checkpoint_bytes: 536_870_912}))
  end

  @tag :postgres
  test "PostgreSQL: cold BEAM recovers a pruned Approval checkpoint without preloading Approval",
       ctx do
    exercise_cold_beam_postgres(ctx)
  end
end
