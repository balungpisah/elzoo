# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.PrefixIdentityTest do
  use ExUnit.Case, async: true
  alias Elzoo.DurableLog
  alias Elzoo.DurableLog.Store

  defmodule LegacyStore do
    def capabilities(_), do: %{append_visibility: :staged_uncommitted_tail}
    def read(_, _, _, _), do: {:ok, [], %{revision: 2, low_water: 0}}
  end

  defmodule AttestingStore do
    defdelegate capabilities(store), to: LegacyStore
    def read_with_prefix_identity({__MODULE__, fun}, _, _, _), do: fun.()
  end

  test "ordinary reads through a legacy wrapper do not require an identity" do
    store = {LegacyStore, nil}

    assert {:ok, [], %{revision: 2, capabilities: %{append_visibility: :staged_uncommitted_tail}}} =
             DurableLog.read(store, "stream", 3, 1)

    assert {:error, :prefix_identity_unsupported} =
             DurableLog.read_with_prefix_identity(store, "stream", 3, 1)
  end

  test "attested reads validate the token and decorate the same head" do
    head = %{revision: 2, low_water: 0, staged_tail: %{sequence: 3}}
    identity = <<17::128, 0::64, 0::64>>
    store = {AttestingStore, fn -> {:ok, [], head, identity} end}

    assert {:ok, [], ^head, ^identity} =
             Store.read(store, :read_with_prefix_identity, ["stream", 3, 1])

    assert {:ok, [], decorated, ^identity} =
             DurableLog.read_with_prefix_identity(store, "stream", 3, 1)

    assert decorated == Map.put(head, :capabilities, %{append_visibility: :staged_uncommitted_tail})

    for reply <- [
          {:ok, [], head},
          {:ok, [], head, <<17::128, 0::64>>},
          {:ok, [], head, <<0::128, 1::64, 0::64>>},
          {:ok, [], head, <<17::128, -1::signed-64, 0::64>>},
          {:ok, [], head, <<17::128, 0::64, -1::signed-64>>},
          {:ok, [], head, <<17::128, 0::64, 0::64, 0>>},
          {:ok, [], head, :identity},
          {:ok, [], %{head | low_water: 3}, identity}
        ] do
      assert {:error, :malformed} =
               DurableLog.read_with_prefix_identity(
                 {AttestingStore, fn -> reply end},
                 "stream",
                 3,
                 1
               )
    end
  end

  test "an exported operation's failure remains an ordinary read error" do
    crashed = {AttestingStore, fn -> exit(:failed) end}
    assert {:error, :unavailable} = DurableLog.read_with_prefix_identity(crashed, "stream", 3, 1)

    for error <- [:caller_transaction, {:pruned, 1}, :prefix_identity_unsupported] do
      store = {AttestingStore, fn -> {:error, error} end}
      assert {:error, ^error} = DurableLog.read_with_prefix_identity(store, "stream", 3, 1)
    end
  end
end
