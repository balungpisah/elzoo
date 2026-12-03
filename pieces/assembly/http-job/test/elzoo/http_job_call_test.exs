# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.HttpJobCallTest do
  @moduledoc """
  ELZ-511: Elzoo.HttpJob.Call.run/3 on a test Task.Supervisor, through
  runtime/bounded-call. Holds are by message; 30,000 ms is only the failure
  bound.
  """
  use ExUnit.Case, async: false
  alias Elzoo.HttpJob.Call

  @bound 30_000

  setup do
    %{sup: start_supervised!({Task.Supervisor, max_children: 100}, id: :calls)}
  end

  # Runs `call` in a spawned caller (trapping exits when asked) and returns its
  # result and the messages it holds after the return.
  defp in_caller(call, trap) do
    test = self()

    caller =
      spawn(fn ->
        Process.flag(:trap_exit, trap)
        result = call.()
        {:messages, messages} = Process.info(self(), :messages)
        send(test, {:caller_done, self(), result, messages})
      end)

    {caller, Process.monitor(caller)}
  end

  defp await_caller({caller, ref}) do
    receive do
      {:caller_done, ^caller, result, messages} ->
        assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, @bound
        {result, messages}

      {:DOWN, ^ref, :process, ^caller, reason} ->
        flunk("the caller died: #{inspect(reason)}")
    after
      @bound -> flunk("the caller did not return")
    end
  end

  defp trace?(message) do
    case message do
      {:EXIT, _, _} -> true
      {:DOWN, _, _, _, _} -> true
      {ref, _} when is_reference(ref) -> true
      _ -> false
    end
  end

  # A function that reports its process and waits for :go.
  defp held(test) do
    fn ->
      send(test, {:held, self()})

      receive do
        :go -> :done
      end
    end
  end

  test "call_leaves_no_message", %{sup: sup} do
    {results, messages} =
      await_caller(
        in_caller(
          fn ->
            replies = for i <- 1..500, do: Call.run(sup, 1_000, fn -> i end)
            raises = for _ <- 1..10, do: Call.run(sup, 1_000, fn -> raise "boom" end)
            timeouts = for _ <- 1..10, do: Call.run(sup, 10, fn -> receive do: (:never -> :ok) end)
            {replies, raises, timeouts}
          end,
          true
        )
      )

    {replies, raises, timeouts} = results
    assert replies == for(i <- 1..500, do: {:ok, i})
    assert raises == List.duplicate({:error, :call_failed}, 10)
    assert timeouts == List.duplicate({:error, :call_timeout}, 10)
    refute Enum.any?(messages, &trace?/1), inspect(messages, limit: 5)
  end

  test "killed_call", %{sup: sup} do
    test = self()

    for trap <- [false, true] do
      caller = in_caller(fn -> Call.run(sup, @bound, held(test)) end, trap)
      assert_receive {:held, child}, @bound
      Process.exit(child, :kill)
      assert {{:error, :call_failed}, messages} = await_caller(caller)
      refute Enum.any?(messages, &trace?/1), "trap #{trap}: #{inspect(messages)}"
    end
  end

  test "caller_death_stops_call", %{sup: sup} do
    test = self()
    {caller, _ref} = in_caller(fn -> Call.run(sup, @bound, held(test)) end, false)
    assert_receive {:held, child}, @bound
    ref = Process.monitor(child)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^child, _}, @bound
    wait_until(fn -> Task.Supervisor.children(sup) == [] end)
  end

  test "slot_free_on_return" do
    one = start_supervised!({Task.Supervisor, max_children: 1}, id: :one)

    for i <- 1..200 do
      assert Call.run(one, 1_000, fn -> i end) == {:ok, i}
    end
  end

  defp wait_until(check, tries \\ @bound) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(1)
        wait_until(check, tries - 1)
    end
  end
end
