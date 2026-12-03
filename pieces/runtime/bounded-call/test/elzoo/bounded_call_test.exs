# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.BoundedCallTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Elzoo.BoundedCall

  # The failure bound only: holds are by message, never by sleep.
  @bound 30_000

  setup do
    sup = start_supervised!({Task.Supervisor, max_children: 1_000}, id: :sup)
    %{sup: sup}
  end

  defp opts(:plain, _sup), do: []
  defp opts(:supervised, sup), do: [supervisor: sup]

  defp variants, do: [:plain, :supervised]

  # Runs `call` in a fresh caller process (trapping exits when asked) and
  # returns {caller_pid, result, mailbox_after, monitors_after, trap_after}.
  defp in_caller(call, trap \\ false) do
    test = self()

    caller =
      spawn(fn ->
        Process.flag(:trap_exit, trap)
        result = call.()
        {:messages, mailbox} = Process.info(self(), :messages)
        {:monitors, monitors} = Process.info(self(), :monitors)
        {:trap_exit, trapping} = Process.info(self(), :trap_exit)
        send(test, {:done, self(), result, mailbox, monitors, trapping})
        receive do: (:exit -> :ok)
      end)

    receive do
      {:done, ^caller, result, mailbox, monitors, trapping} ->
        send(caller, :exit)
        {caller, result, mailbox, monitors, trapping}
    after
      @bound -> flunk("the caller did not return")
    end
  end

  # The work's guard: its one link that is not a supervisor (a supervised work
  # process is linked to its Task.Supervisor too).
  defp guard_of(work) do
    {:links, links} = Process.info(work, :links)

    [guard] =
      Enum.reject(links, fn pid ->
        {:dictionary, dict} = Process.info(pid, :dictionary)
        Keyword.has_key?(dict, :"$initial_call")
      end)

    guard
  end

  # A fun that reports its own pid and its guard's pid, then waits for :go.
  defp held(test, value \\ :done) do
    fn ->
      send(test, {:held, self(), guard_of(self())})

      receive do
        :go -> value
      end
    end
  end

  test "returns_value", %{sup: sup} do
    for v <- variants() do
      assert BoundedCall.run(fn -> 42 end, 1_000, opts(v, sup)) == {:ok, 42}
    end
  end

  test "no_trace_after_value", %{sup: sup} do
    for v <- variants() do
      {_, results, mailbox, monitors, trapping} =
        in_caller(
          fn -> for i <- 1..500, do: BoundedCall.run(fn -> i end, 1_000, opts(v, sup)) end,
          true
        )

      assert results == for(i <- 1..500, do: {:ok, i})
      assert mailbox == [], "#{v}: #{inspect(mailbox, limit: 3)}"
      assert monitors == []
      assert trapping == true
    end
  end

  test "no_link", %{sup: sup} do
    for v <- variants() do
      test = self()

      caller =
        spawn(fn -> send(test, {:result, BoundedCall.run(held(test), @bound, opts(v, sup))}) end)

      assert_receive {:held, work, guard}, @bound
      {:links, links} = Process.info(caller, :links)
      refute work in links
      refute guard in links
      assert links == []
      send(work, :go)
      assert_receive {:result, {:ok, :done}}, @bound
    end
  end

  test "crash_is_result", %{sup: sup} do
    funs = [
      fn -> raise "secret-raised-text" end,
      fn -> throw(:secret_thrown) end,
      fn -> exit(:boom) end,
      fn -> Process.exit(self(), :kill) end
    ]

    for v <- variants(), fun <- funs do
      log =
        capture_log(fn ->
          # A non-trapping caller survives.
          # in_caller/2 only returns if the caller survived to report.
          {_, result, _, _, _} = in_caller(fn -> BoundedCall.run(fun, 1_000, opts(v, sup)) end)
          assert result == {:error, :crashed}

          # A trapping caller keeps no message.
          {_, result, mailbox, monitors, true} =
            in_caller(fn -> BoundedCall.run(fun, 1_000, opts(v, sup)) end, true)

          assert result == {:error, :crashed}
          assert mailbox == []
          assert monitors == []
        end)

      refute log =~ "secret", "#{v}: #{log}"
    end
  end

  test "killed_from_outside", %{sup: sup} do
    for v <- variants() do
      test = self()

      caller =
        spawn(fn -> send(test, {:result, BoundedCall.run(held(test), @bound, opts(v, sup))}) end)

      caller_ref = Process.monitor(caller)
      assert_receive {:held, work, _guard}, @bound
      Process.exit(work, :kill)
      assert_receive {:result, {:error, :crashed}}, @bound
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}, @bound
    end
  end

  test "timeout", %{sup: sup} do
    for v <- variants() do
      test = self()

      caller =
        spawn(fn ->
          result = BoundedCall.run(held(test), 50, opts(v, sup))
          # Report whether the work's process was alive when run returned.
          send(test, {:result, result})

          receive do
            :check -> send(test, {:mailbox, Process.info(self(), :messages)})
          end
        end)

      assert_receive {:held, work, _guard}, @bound
      ref = Process.monitor(work)
      assert_receive {:result, {:error, :timeout}}, @bound
      # At return the work's process had ended: its DOWN is already here.
      assert_receive {:DOWN, ^ref, :process, ^work, _}, 0
      # Releasing it later sends nothing to the caller.
      send(work, :go)
      send(caller, :check)
      assert_receive {:mailbox, {:messages, []}}, @bound
    end
  end

  test "answer_before_stop_is_taken", %{sup: sup} do
    for v <- variants(), {value, expected} <- [{:x, {:ok, :x}}, {:raise, {:error, :crashed}}] do
      test = self()

      fun = fn ->
        send(test, {:held, self(), guard_of(self())})

        receive do
          :go -> if value == :raise, do: raise("late"), else: value
        end
      end

      caller = spawn(fn -> send(test, {:result, BoundedCall.run(fun, 100, opts(v, sup))}) end)
      assert_receive {:held, work, guard}, @bound
      :erlang.suspend_process(guard)
      work_ref = Process.monitor(work)
      send(work, :go)
      # The answer (the work's exit) reaches the suspended guard's mailbox.
      assert_receive {:DOWN, ^work_ref, :process, ^work, _}, @bound
      # Wait until the caller's bound has passed and its stop is queued too.
      wait_until(fn -> stop_queued?(guard) end)
      :erlang.resume_process(guard)
      assert_receive {:result, ^expected}, @bound
      ref = Process.monitor(caller)
      assert_receive {:DOWN, ^ref, :process, ^caller, _}, @bound
    end
  end

  defp stop_queued?(guard) do
    {:messages, messages} = Process.info(guard, :messages)
    Enum.any?(messages, &match?({_, :stop}, &1))
  end

  defp wait_until(check) do
    Enum.find_value(1..(@bound * 2), fn _ -> check.() || (Process.sleep(1) && nil) end) ||
      flunk("condition not reached")
  end

  test "caller_death_stops_work", %{sup: sup} do
    for v <- variants() do
      test = self()
      caller = spawn(fn -> BoundedCall.run(held(test), @bound, opts(v, sup)) end)
      assert_receive {:held, work, _guard}, @bound
      ref = Process.monitor(work)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^work, _}, @bound

      if v == :supervised do
        wait_until(fn -> Task.Supervisor.children(sup) == [] end)
      end
    end
  end

  test "callers", %{sup: sup} do
    for v <- variants() do
      {caller, result, _, _, _} =
        in_caller(fn -> BoundedCall.run(fn -> Process.get(:"$callers") end, 1_000, opts(v, sup)) end)

      assert {:ok, [^caller | _]} = result
    end
  end

  test "invalid_timeout", %{sup: sup} do
    for v <- variants(), t <- [-1, 1.5, :infinity, 4_294_967_296] do
      assert_no_spawn(fn ->
        assert_raise FunctionClauseError, fn -> BoundedCall.run(fn -> :ran end, t, opts(v, sup)) end
      end)
    end

    for bad <- [[foo: 1], [supervisor: sup, foo: 1], [supervisor: "sup"], :bad] do
      assert_no_spawn(fn ->
        assert_raise ArgumentError, fn -> BoundedCall.run(fn -> :ran end, 10, bad) end
      end)
    end

    refute_received :ran
  end

  defp assert_no_spawn(fun) do
    test = self()

    collector =
      spawn(fn ->
        loop = fn loop, acc ->
          receive do
            {:report, to} ->
              send(to, {:spawned, acc})
              loop.(loop, acc)

            {:trace, ^test, :spawn, pid, _} ->
              loop.(loop, [pid | acc])

            _ ->
              loop.(loop, acc)
          end
        end

        loop.(loop, [])
      end)

    1 = :erlang.trace(self(), true, [:procs, {:tracer, collector}])

    try do
      fun.()
    after
      :erlang.trace(self(), false, [:procs])
    end

    delivered = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^delivered}
    send(collector, {:report, self()})
    assert_receive {:spawned, spawned}
    Process.exit(collector, :kill)
    assert spawned == []
  end

  test "supervised: slot_free_at_return" do
    sup = start_supervised!({Task.Supervisor, max_children: 1}, id: :one)

    for i <- 1..1_000 do
      assert {:ok, ^i} = BoundedCall.run(fn -> i end, 1_000, supervisor: sup)
      assert Task.Supervisor.children(sup) == []
    end
  end

  test "supervised: return_waits_for_slot_release", %{sup: sup} do
    test = self()

    caller =
      spawn(fn -> send(test, {:result, BoundedCall.run(held(test), @bound, supervisor: sup)}) end)

    assert_receive {:held, work, _guard}, @bound
    :sys.suspend(sup)
    send(work, :go)
    refute_receive {:result, _}, 1_000
    :sys.resume(sup)
    assert_receive {:result, {:ok, :done}}, @bound
    assert Task.Supervisor.children(sup) == []
    ref = Process.monitor(caller)
    assert_receive {:DOWN, ^ref, :process, ^caller, _}, @bound
  end

  test "supervised: not_started" do
    test = self()
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    assert BoundedCall.run(fn -> send(test, :ran) end, 1_000, supervisor: dead) == {:error, :not_started}

    full = start_supervised!({Task.Supervisor, max_children: 1}, id: :full)
    spawn(fn -> send(test, {:first, BoundedCall.run(held(test), @bound, supervisor: full)}) end)
    assert_receive {:held, work, _}, @bound
    assert BoundedCall.run(fn -> send(test, :ran) end, 1_000, supervisor: full) == {:error, :not_started}
    send(work, :go)
    assert_receive {:first, {:ok, :done}}, @bound
    refute_received :ran
  end

  test "supervised: late_start_runs_nothing" do
    sup = start_supervised!({Task.Supervisor, max_children: 10}, id: :late)
    test = self()

    log =
      capture_log(fn ->
        :sys.suspend(sup)
        assert BoundedCall.run(fn -> send(test, :ran) end, 100, supervisor: sup) == {:error, :timeout}
        :sys.resume(sup)
        # The supervisor now performs the start the dead guard asked for.
        refute_receive :ran, 1_000
        wait_until(fn -> Task.Supervisor.children(sup) == [] end)
      end)

    assert log == ""
  end

  # A stand-in for a Task.Supervisor that starts the child as Task.Supervisor
  # does (Task.Supervised.start_link/3 inside the start call), waits until the
  # child is blocked, and is killed before it replies: the start's outcome is
  # unknown to the caller of start_child.
  defp start_then_die(test) do
    spawn(fn ->
      Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})

      receive do
        {:"$gen_call", _from, {:start_task, args, _restart, _shutdown}} ->
          {:ok, child} = apply(Task.Supervised, :start_link, args)
          send(test, {:child, child})
          wait_until(fn -> Process.info(child, :status) in [{:status, :waiting}, nil] end)
          Process.exit(self(), :kill)
      end
    end)
  end

  test "supervised: single_start" do
    test = self()
    sup = start_then_die(test)

    fun = fn ->
      send(test, :ran)
      receive do: (:never -> :ok)
    end

    assert BoundedCall.run(fun, 1_000, supervisor: sup) == {:error, :not_started}
    assert_received {:child, child}
    ref = Process.monitor(child)
    assert_receive {:DOWN, ^ref, :process, ^child, _}, @bound
    refute_received :ran
  end

  # A stand-in that passes each call on to the Task.Supervisor `real`, except
  # the start: it starts the child on `real`, waits until the child is
  # blocked, and then answers :ignore (`how: :answer`, staying alive) or exits
  # :normal with no answer (`how: :exit`).
  defp proxy(test, real, how) do
    spawn(fn ->
      receive do
        {:"$gen_call", from, {:start_task, _, _, _} = start} ->
          {:ok, child} = GenServer.call(real, start)
          send(test, {:child, child})
          wait_until(fn -> Process.info(child, :status) in [{:status, :waiting}, nil] end)

          case how do
            :answer -> GenServer.reply(from, :ignore)
            :exit -> exit(:normal)
          end
      end

      forward(real)
    end)
  end

  defp forward(real) do
    receive do
      {:"$gen_call", from, call} -> GenServer.reply(from, GenServer.call(real, call))
    end

    forward(real)
  end

  test "supervised: uncommitted_start_ends_its_work" do
    real = start_supervised!({Task.Supervisor, max_children: 1}, id: :real)
    test = self()

    for how <- [:answer, :exit] do
      fun = fn -> send(test, :ran) end
      assert BoundedCall.run(fun, 1_000, supervisor: proxy(test, real, how)) == {:error, :not_started}
      assert_received {:child, child}
      refute Process.alive?(child)

      # Answered: terminate_child/2 reached `real` before the return. Exited:
      # `real` frees the slot once it reads the child's exit.
      if how == :answer,
        do: assert(Task.Supervisor.children(real) == []),
        else: wait_until(fn -> Task.Supervisor.children(real) == [] end)

      assert BoundedCall.run(fn -> :next end, 1_000, supervisor: real) == {:ok, :next}
      refute_received :ran
    end
  end

  test "example: both variants from a trapping caller, mailbox empty" do
    path = Path.expand("../../examples/elzoo/bounded_call.exs", __DIR__)

    {_, result, mailbox, _, _} =
      in_caller(
        fn ->
          ExUnit.CaptureIO.capture_io(fn -> send(self(), {:example, Code.eval_file(path)}) end)
          receive do: ({:example, {results, _}} -> results)
        end,
        false
      )

    assert result == %{
             plain_value: {:ok, 3},
             plain_crash: {:error, :crashed},
             plain_timeout: {:error, :timeout},
             supervised_value: {:ok, :ok},
             supervised_slots_free: true,
             mailbox: []
           }

    # The example's own Task.Supervisor link may leave an EXIT once it stops.
    assert Enum.all?(mailbox, &match?({:EXIT, _, _}, &1))
  end
end
