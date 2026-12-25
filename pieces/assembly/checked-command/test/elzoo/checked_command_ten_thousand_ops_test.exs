# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/checked_command_test_helper.exs", __DIR__)

defmodule Elzoo.CheckedCommandTenThousandOpsTest do
  use ExUnit.Case, async: false

  import Elzoo.CheckedCommandTest.Support

  alias Elzoo.CheckedCommand
  alias Elzoo.CheckedCommandTest.Probe

  setup_all do
    setup_repo!()
  end

  setup do
    setup_postgres!()
  end

  defp exercise_ten_thousand(store, outbox) do
    handle =
      scenario_handle(store, %{
        window_ms: 50,
        max_skew_ms: 0,
        checkpoint_rows: 16,
        outbox: outbox
      })

    for n <- 1..10_000 do
      assert {:completed, %{revision: ^n}} =
               run(handle, "op-#{n}", "counter", n - 1, %{"value" => "v"}, 1_000 + n)

      if outbox, do: assert([_item] = ack_all(store))
      if rem(n, 1_000) == 0, do: Probe.reset(store)
    end

    Probe.reset(store)
    assert {:ok, %{revision: 10_000}} = read_resource(handle, "counter")
    calls = Probe.calls(store)
    assert Enum.count(calls, &(&1 == {:latest_checkpoint})) == 1
    assert Enum.count(calls, &match?({:read, _from, _count}, &1)) <= 1
    tail = for {:read, _from, count} <- calls, reduce: 0, do: (total -> total + count)
    assert tail <= 16
    head = store_head(store)
    assert head.revision == 10_000 and head.low_water == 0
    assert map_size(projection!(store).receipts) <= 50 + 16

    assert {:ok, %{checkpoint: 10_000, low_water: 10_000}} =
             CheckedCommand.maintain(handle, "tenant-1", 11_000)
  end

  @tag timeout: 1_800_000
  test "Memory: 10,000 operations with expiring receipts and acknowledged items, then a bounded load" do
    exercise_ten_thousand(probe_memory(), "notify")
  end

  @tag :postgres
  @tag timeout: 1_800_000
  test "PostgreSQL: 10,000 operations with expiring receipts and no outbox, then a bounded load",
       ctx do
    exercise_ten_thousand(probe_postgres(ctx), nil)
  end
end
