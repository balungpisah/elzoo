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
  defp in_caller(call, trap \\ false), do: await_caller(start_caller(call, trap))

  defp start_caller(call, trap) do
    test = self()

    spawn(fn ->
      Process.flag(:trap_exit, trap)
      result = call.()
      {:messages, mailbox} = Process.info(self(), :messages)
      {:monitors, monitors} = Process.info(self(), :monitors)
      {:trap_exit, trapping} = Process.info(self(), :trap_exit)
      send(test, {:done, self(), result, mailbox, monitors, trapping})
      receive do: (:exit -> :ok)
    end)
  end

  defp await_caller(caller) do
    receive do
      {:done, ^caller, result, mailbox, monitors, trapping} ->
        send(caller, :exit)
        {caller, result, mailbox, monitors, trapping}
    after
      @bound -> flunk("the caller did not return")
    end
  end

  # The work's guard: the one process linked to the work or monitoring it that
  # is not a supervisor (a supervised work process is linked to its
  # Task.Supervisor too). Links or monitors alone would tie the tests that use
  # it to one of the two, and the negative controls drop each.
  defp guard_of(work) do
    {:links, links} = Process.info(work, :links)
    {:monitored_by, watchers} = Process.info(work, :monitored_by)

    [guard] =
      (links ++ watchers)
      |> Enum.filter(&is_pid/1)
      |> Enum.uniq()
      |> Enum.reject(fn pid ->
        {:dictionary, dict} = Process.info(pid, :dictionary)
        Keyword.has_key?(dict, :"$initial_call")
      end)

    guard
  end

  # Spawns a stand-in that claims the Task.Supervisor $initial_call and returns
  # its pid only once the claim is in place, so a run never reads it early.
  defp claiming(fun) do
    test = self()

    pid =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, {:claimed, self()})
        fun.()
      end)

    receive do
      {:claimed, ^pid} -> pid
    after
      @bound -> flunk("the stand-in did not claim")
    end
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
          Process.flag(:trap_exit, true)
          result = BoundedCall.run(held(test), 50, opts(v, sup))
          children = Task.Supervisor.children(sup)
          send(test, {:result, result, Process.info(self(), :monitors), children})

          receive do
            :check -> send(test, {:mailbox, Process.info(self(), :messages)})
          end
        end)

      assert_receive {:held, work, _guard}, @bound
      ref = Process.monitor(work)
      assert_receive {:result, {:error, :timeout}, {:monitors, []}, []}, @bound
      # Wait for the monitor installed by this test process rather than timeout 0
      # (the guard's monitor/exit signal can outrace our cross-sender monitor setup).
      refute Process.alive?(work)
      assert_receive {:DOWN, ^ref, :process, ^work, _}, @bound
      # Releasing it later sends nothing to the trapping caller.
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

  # The reverse order of answer_before_stop_is_taken: the stop reaches the
  # suspended guard first and the work's answer behind it. The answer is still
  # the result, not the bound's timeout.
  test "answer_behind_the_stop_is_taken", %{sup: sup} do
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
      wait_until(fn -> stop_queued?(guard) end)
      work_ref = Process.monitor(work)
      send(work, :go)
      assert_receive {:DOWN, ^work_ref, :process, ^work, _}, @bound
      :erlang.resume_process(guard)
      assert_receive {:result, ^expected}, @bound
      ref = Process.monitor(caller)
      assert_receive {:DOWN, ^ref, :process, ^caller, _}, @bound
      if v == :supervised, do: assert(Task.Supervisor.children(sup) == [])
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
        in_caller(fn ->
          BoundedCall.run(fn -> Process.get(:"$callers") end, 1_000, opts(v, sup))
        end)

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
    assert_not_started(fn -> send(test, :ran) end, dead)

    full = start_supervised!({Task.Supervisor, max_children: 1}, id: :full)
    spawn(fn -> send(test, {:first, BoundedCall.run(held(test), @bound, supervisor: full)}) end)
    assert_receive {:held, work, _}, @bound
    assert_not_started(fn -> send(test, :ran) end, full)
    send(work, :go)
    assert_receive {:first, {:ok, :done}}, @bound
    refute_received :ran
  end

  # :not_started with no trace in a trapping caller.
  defp assert_not_started(fun, sup) do
    {_, result, mailbox, monitors, true} =
      in_caller(fn -> BoundedCall.run(fun, 1_000, supervisor: sup) end, true)

    assert result == {:error, :not_started}
    assert mailbox == []
    assert monitors == []
  end

  test "supervised: late_start_runs_nothing" do
    sup = start_supervised!({Task.Supervisor, max_children: 10}, id: :late)
    test = self()

    log =
      capture_log(fn ->
        :sys.suspend(sup)

        {_, result, mailbox, monitors, true} =
          in_caller(
            fn -> BoundedCall.run(fn -> send(test, :ran) end, 100, supervisor: sup) end,
            true
          )

        assert {result, mailbox, monitors} == {{:error, :timeout}, [], []}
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
    claiming(fn ->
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

    # Under :owner the refused start falls back to the plain variant: one run.
    owner = start_then_die(test)

    {_, result, _, _, _} =
      in_caller(fn ->
        Process.put(:"$ancestors", [owner])

        BoundedCall.run(
          fn ->
            send(test, :ran)
            :plain
          end,
          1_000,
          supervisor: :owner
        )
      end)

    assert result == {:ok, :plain}
    assert_received {:child, child}
    ref = Process.monitor(child)
    assert_receive {:DOWN, ^ref, :process, ^child, _}, @bound
    assert_received :ran
    refute_received :ran
  end

  # A stand-in that passes each call on to the Task.Supervisor `real`, except
  # the start: it starts the child on `real`, waits until the child is
  # blocked, and then answers :ignore (`how: :answer`, staying alive) or exits
  # :normal with no answer (`how: :exit`).
  defp proxy(test, real, how) do
    claiming(fn ->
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

      assert BoundedCall.run(fun, 1_000, supervisor: proxy(test, real, how)) ==
               {:error, :not_started}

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

  ## The explicit forms: supervisor: sup and supervisor: :owner

  # A Task.Supervisor under its own parent process, which the test can kill.
  defp sup_with_parent(opts \\ []) do
    test = self()

    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link(opts)
        send(test, {:sup, sup})
        receive do: (:never -> :ok)
      end)

    assert_receive {:sup, sup}, @bound
    {parent, sup}
  end

  # A fun that reports :entered with its pid and guard, then blocks.
  defp entered(test) do
    fn ->
      send(test, {:entered, self(), guard_of(self())})
      receive do: (:never -> :ok)
    end
  end

  test "owner_stop_waits_for_the_work" do
    test = self()

    for form <- [:owner, :sup], stop <- [:stop, :kill_parent] do
      {parent, sup} = sup_with_parent()
      option = if form == :owner, do: :owner, else: sup

      {:ok, _caller} =
        Task.Supervisor.start_child(sup, fn ->
          BoundedCall.run(entered(test), 10_000, supervisor: option)
        end)

      assert_receive {:entered, work, guard}, @bound
      :erlang.suspend_process(guard)

      case stop do
        :stop ->
          :ok = Supervisor.stop(sup)

        :kill_parent ->
          ref = Process.monitor(sup)

          # The killed parent makes the test's own supervisor log its exit.
          capture_log(fn ->
            Process.exit(parent, :kill)
            assert_receive {:DOWN, ^ref, :process, ^sup, _}, @bound
          end)
      end

      refute Process.alive?(work), "#{form} #{stop}: the work outlived the stop"
      # The guard may have ended meanwhile; resuming a dead process raises.
      try do
        :erlang.resume_process(guard)
      catch
        _, _ -> :ok
      end

      Process.exit(parent, :kill)
    end
  end

  test "owner falls back to the plain variant, fun run once" do
    test = self()
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    agent = start_supervised!({Agent, fn -> :state end})
    dynamic = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    claims = claims_and_exits()
    full = start_supervised!({Task.Supervisor, max_children: 1}, id: :owner_full)
    spawn(fn -> send(test, {:first, BoundedCall.run(held(test), @bound, supervisor: full)}) end)
    assert_receive {:held, work, _}, @bound

    for head <- [[dead], [agent], [dynamic], [claims], [:a_name], :absent, [full]] do
      # Both attempts' messages are flushed: nothing is left after a fallback.
      {_, result, mailbox, monitors, _} =
        in_caller(fn ->
          if head == :absent,
            do: Process.delete(:"$ancestors"),
            else: Process.put(:"$ancestors", head)

          BoundedCall.run(
            fn ->
              send(test, {:ran, head})
              :value
            end,
            1_000,
            supervisor: :owner
          )
        end)

      assert result == {:ok, :value}, inspect(head)
      assert {mailbox, monitors} == {[], []}, inspect(head)
      assert_received {:ran, ^head}
      refute_received {:ran, ^head}
    end

    send(work, :go)
    assert_receive {:first, {:ok, :done}}, @bound
    assert Process.alive?(agent) and Process.alive?(dynamic)
  end

  # A process that claims the Task.Supervisor $initial_call and exits on a call.
  defp claims_and_exits do
    claiming(fn ->
      receive do: (_ -> exit(:normal))
    end)
  end

  test "plain_form_takes_no_slot" do
    sup = start_supervised!({Task.Supervisor, max_children: 2}, id: :two)
    test = self()
    {:ok, first} = Task.Supervisor.start_child(sup, fn -> BoundedCall.run(held(test), 10_000) end)
    assert_receive {:held, work, _}, @bound
    assert {:ok, second} = Task.Supervisor.start_child(sup, fn -> receive do: (:never -> :ok) end)
    assert Enum.sort(Task.Supervisor.children(sup)) == Enum.sort([first, second])
    refute work in Task.Supervisor.children(sup)
    send(work, :go)
  end

  test "explicit_form_limits" do
    test = self()
    {parent, sup} = sup_with_parent()
    caller = start_caller(fn -> BoundedCall.run(entered(test), 10_000, supervisor: sup) end, true)
    assert_receive {:entered, work, _guard}, @bound
    ref = Process.monitor(work)
    Process.exit(sup, :kill)
    assert_receive {:DOWN, ^ref, :process, ^work, _}, @bound
    {_, result, mailbox, monitors, true} = await_caller(caller)
    assert result in [{:error, :crashed}, {:error, :timeout}]
    assert {mailbox, monitors} == {[], []}
    Process.exit(parent, :kill)
  end

  test "not_a_task_supervisor" do
    test = self()
    agent = start_supervised!({Agent, fn -> :state end})
    dynamic = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    for sup <- [agent, dynamic, :not_registered_anywhere] do
      assert_not_started(fn -> send(test, :ran) end, sup)
    end

    refute_received :ran
    assert Process.alive?(agent) and Process.alive?(dynamic)
    assert Agent.get(agent, & &1) == :state
  end

  defmodule Via do
    @moduledoc false
    # whereis_name/1 is all GenServer.whereis/1 calls.
    def whereis_name({:to, pid}), do: pid
    def whereis_name(:nothing), do: :undefined
    def whereis_name(:raises), do: raise("lookup failed")

    def whereis_name({:flip, counter, first, later}),
      do: if(:atomics.add_get(counter, 1, 1) == 1, do: first, else: later)

    def send(name, message), do: Kernel.send(whereis_name(name), message)
  end

  test "name_forms_and_check_then_call" do
    test = self()
    sup = start_supervised!({Task.Supervisor, max_children: 10}, id: :named)
    agent = start_supervised!({Agent, fn -> :state end})
    :yes = :global.register_name({__MODULE__, :sup}, sup)
    :yes = :global.register_name({__MODULE__, :agent}, agent)

    try do
      assert BoundedCall.run(fn -> :via end, 1_000, supervisor: {:via, Via, {:to, sup}}) ==
               {:ok, :via}

      assert BoundedCall.run(fn -> :global end, 1_000, supervisor: {:global, {__MODULE__, :sup}}) ==
               {:ok, :global}

      for name <- [
            {:via, Via, {:to, agent}},
            {:global, {__MODULE__, :agent}},
            {:via, Via, :nothing},
            {:via, Via, :raises}
          ] do
        assert_not_started(fn -> send(test, :ran) end, name)
      end

      # Resolved once: the Task.Supervisor first, the Agent on any later lookup.
      flip = {:via, Via, {:flip, :atomics.new(1, []), sup, agent}}
      assert BoundedCall.run(fn -> :checked end, 1_000, supervisor: flip) == {:ok, :checked}
      refute_received :ran
      assert Process.alive?(agent)
      assert Process.info(agent, :messages) == {:messages, []}
      assert Agent.get(agent, & &1) == :state
    after
      :global.unregister_name({__MODULE__, :sup})
      :global.unregister_name({__MODULE__, :agent})
    end
  end

  ## Review of #1314: a work process that ends before its first act, and guard death

  # Starts `call` in a caller and returns its result, or flunks when the caller
  # has not returned within `within` ms (the hang the guard-side monitor removes).
  defp bounded_result(call, within) do
    test = self()
    caller = spawn(fn -> send(test, {:bounded_result, self(), call.()}) end)

    receive do
      {:bounded_result, ^caller, result} -> result
    after
      within ->
        Process.exit(caller, :kill)
        flunk("run did not return within #{within} ms")
    end
  end

  # A stand-in Task.Supervisor that starts the child as Task.Supervisor does,
  # kills it before its first act, and only then replies {:ok, child}; any later
  # call (terminate_child/2) is answered {:error, :not_found}.
  defp start_kill_reply(test) do
    claiming(fn ->
      receive do
        {:"$gen_call", from, {:start_task, args, _restart, _shutdown}} ->
          Process.flag(:trap_exit, true)
          {:ok, child} = apply(Task.Supervised, :start_link, args)
          Process.exit(child, :kill)
          receive do: ({:EXIT, ^child, _} -> :ok)
          send(test, {:child, child})
          GenServer.reply(from, {:ok, child})
      end

      answer_not_found()
    end)
  end

  defp answer_not_found do
    receive do
      {:"$gen_call", from, _} -> GenServer.reply(from, {:error, :not_found})
    end

    answer_not_found()
  end

  test "supervised: work_ended_before_first_act" do
    test = self()

    # A stand-in that kills the child before it replies {:ok, child}.
    sup = start_kill_reply(test)
    fun = fn -> send(test, :ran) end

    assert bounded_result(fn -> BoundedCall.run(fun, 200, supervisor: sup) end, 5_000) ==
             {:error, :not_started}

    assert_received {:child, _}
    refute_received :ran

    # A real Task.Supervisor whose new child gets :shutdown (the signal of an
    # orderly stop) as soon as it is spawned, through a trace of the supervisor.
    real = start_supervised!({Task.Supervisor, max_children: 10}, id: :traced)

    tracer =
      spawn(fn ->
        loop = fn loop ->
          receive do
            {:trace, ^real, :spawn, child, _} ->
              Process.exit(child, :shutdown)
              loop.(loop)

            _ ->
              loop.(loop)
          end
        end

        loop.(loop)
      end)

    1 = :erlang.trace(real, true, [:procs, {:tracer, tracer}])

    try do
      for _ <- 1..20 do
        # The trace reaches the tracer asynchronously, so the :shutdown may also
        # come after the go; what is asserted is that run returns.
        assert bounded_result(fn -> BoundedCall.run(fun, 200, supervisor: real) end, 5_000) in [
                 {:error, :crashed},
                 {:error, :not_started},
                 {:error, :timeout},
                 {:ok, :ran}
               ]
      end
    after
      :erlang.trace(real, false, [:procs])
      Process.exit(tracer, :kill)
    end

    wait_until(fn -> Task.Supervisor.children(real) == [] end)
  end

  test "guard_death", %{sup: sup} do
    for v <- variants() do
      test = self()

      caller =
        spawn(fn -> send(test, {:result, BoundedCall.run(held(test), @bound, opts(v, sup))}) end)

      assert_receive {:held, work, guard}, @bound
      ref = Process.monitor(work)
      Process.exit(guard, :kill)
      assert_receive {:result, {:error, :crashed}}, 5_000
      assert_receive {:DOWN, ^ref, :process, ^work, _}, @bound
      if v == :supervised, do: wait_until(fn -> Task.Supervisor.children(sup) == [] end)
      caller_ref = Process.monitor(caller)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, _}, @bound
    end
  end

  # A stand-in Task.Supervisor that answers the start call with `answer` and
  # any later call with {:error, :not_found}.
  defp answering(test, answer) do
    claiming(fn ->
      receive do
        {:"$gen_call", from, {:start_task, _args, _restart, _shutdown}} ->
          send(test, {:start_call, self()})
          GenServer.reply(from, answer)
      end

      answer_not_found()
    end)
  end

  test "supervised: ok_without_a_pid_is_not_started" do
    test = self()
    bystander = spawn(fn -> receive do: (:never -> :ok) end)
    Process.register(bystander, :bounded_call_bystander)

    for answer <- [{:ok, :undefined}, {:ok, :bounded_call_bystander}] do
      log =
        capture_log(fn ->
          sup = answering(test, answer)
          assert_not_started(fn -> send(test, :ran) end, sup)

          # Under :owner the refused start falls back to the plain variant.
          owner = answering(test, answer)

          {_, result, _, _, _} =
            in_caller(fn ->
              Process.put(:"$ancestors", [owner])

              BoundedCall.run(
                fn ->
                  send(test, :ran_plain)
                  :plain
                end,
                1_000,
                supervisor: :owner
              )
            end)

          assert result == {:ok, :plain}, inspect(answer)
        end)

      assert log == "", inspect(answer)
      assert_received {:start_call, _}
      assert_received {:start_call, _}
      assert_received :ran_plain
      refute_received :ran
    end

    assert Process.info(bystander, :messages) == {:messages, []}
    Process.exit(bystander, :kill)
  end

  test "owner with a malformed $ancestors runs the plain variant" do
    test = self()

    for ancestors <- [{:error, :not_started}, {:arbitrary, :tuple}, :atom, [:a_name, self()], []] do
      {_, result, _, _, _} =
        in_caller(fn ->
          Process.put(:"$ancestors", ancestors)

          BoundedCall.run(
            fn ->
              send(test, {:ran, ancestors})
              :plain
            end,
            1_000,
            supervisor: :owner
          )
        end)

      assert result == {:ok, :plain}, inspect(ancestors)
      assert_received {:ran, ^ancestors}
    end
  end

  # A pid of a node this one is not connected to.
  defp remote_pid do
    node = "elzoo_absent@nohost"
    :erlang.binary_to_term(<<131, 88, 119, byte_size(node), node::binary, 1::32, 0::32, 1::32>>)
  end

  test "remote values: a remote supervisor is used as given, a remote owner is plain" do
    test = self()
    remote = remote_pid()
    assert node(remote) == :elzoo_absent@nohost

    for sup <- [remote, {:a_name, :elzoo_absent@nohost}] do
      assert_not_started(fn -> send(test, :ran) end, sup)
    end

    refute_received :ran

    {_, result, _, _, _} =
      in_caller(fn ->
        Process.put(:"$ancestors", [remote])

        BoundedCall.run(
          fn ->
            send(test, :ran_plain)
            :plain
          end,
          1_000,
          supervisor: :owner
        )
      end)

    assert result == {:ok, :plain}
    assert_received :ran_plain
  end

  test "valid timeout bounds and a fun of another arity" do
    for v <- [:plain, :supervised], t <- [0, 4_294_967_295] do
      sup = start_supervised!({Task.Supervisor, []}, id: {:bounds, v, t})
      result = BoundedCall.run(fn -> :ok end, t, opts(v, sup))
      assert result in [{:ok, :ok}, {:error, :timeout}], "#{v} #{t}: #{inspect(result)}"
      if t > 0, do: assert(result == {:ok, :ok})
    end

    for fun <- [fn _ -> :ran end, fn _, _ -> :ran end, :not_a_fun] do
      assert_no_spawn(fn ->
        assert_raise FunctionClauseError, fn -> BoundedCall.run(fun, 10) end
      end)
    end
  end

  test "guard_death from a trapping caller, and during the start", %{sup: sup} do
    test = self()

    for v <- variants() do
      caller = start_caller(fn -> BoundedCall.run(held(test), @bound, opts(v, sup)) end, true)
      assert_receive {:held, work, guard}, @bound
      ref = Process.monitor(work)
      Process.exit(guard, :kill)
      assert {_, {:error, :crashed}, [], [], true} = await_caller(caller)
      assert_receive {:DOWN, ^ref, :process, ^work, _}, @bound
    end

    # The guard killed while it waits in the supervisor's start call.
    late = start_supervised!({Task.Supervisor, max_children: 10}, id: :start_kill)
    :sys.suspend(late)

    caller =
      start_caller(
        fn -> BoundedCall.run(fn -> send(test, :ran) end, @bound, supervisor: late) end,
        true
      )

    wait_until(fn -> guard_in_start?(late) end)
    # The pending call is the start helper's; the guard is its one link.
    [helper] = guards_calling(late)
    {:links, [guard]} = Process.info(helper, :links)
    Process.exit(guard, :kill)
    assert {_, {:error, :crashed}, [], [], true} = await_caller(caller)
    :sys.resume(late)
    refute_receive :ran, 1_000
    wait_until(fn -> Task.Supervisor.children(late) == [] end)
  end

  defp guard_in_start?(sup), do: guards_calling(sup) != []

  # Processes with a pending start call in `sup`'s mailbox (the guard's start
  # helper waits in it).
  defp guards_calling(sup) do
    {:messages, messages} = Process.info(sup, :messages)
    for {:"$gen_call", {pid, _}, {:start_task, _, _, _}} <- messages, do: pid
  end

  # The caller's receipt of the work's :DOWN and the guard's exit, with their
  # monotonic trace timestamps, from the trace messages in the mailbox.
  defp caller_and_guard_events(guard, work) do
    receive do
      {:trace_ts, _, :receive, {:DOWN, _, :process, ^work, _}, at} ->
        [{:work_down, at} | caller_and_guard_events(guard, work)]

      {:trace_ts, ^guard, :exit, _, at} ->
        [{:guard_exit, at} | caller_and_guard_events(guard, work)]

      {:trace_ts, _, _, _, _} ->
        caller_and_guard_events(guard, work)

      {:trace_ts, _, _, _, _, _} ->
        caller_and_guard_events(guard, work)
    after
      0 -> []
    end
  end

  describe "at_bound/3: the caller's step when its bound passes" do
    # Runs at_bound/3 in a fresh caller whose mailbox `load` fills first,
    # against a stand-in guard the caller monitors. On the stop the stand-in
    # does `on_stop.(tag)` and then exits :normal; `:ignore` makes it ignore the
    # stop. Returns the result, whether the guard is alive afterwards, and the
    # messages left.
    defp at_bound_with(load, on_stop, work \\ nil) do
      {_, result, _, _, _} =
        in_caller(fn ->
          caller = self()
          tag = make_ref()

          {guard, monitor} =
            spawn_monitor(fn ->
              receive do
                {^tag, :stop} when on_stop == :ignore -> receive do: (:never -> :ok)
                {^tag, :stop} -> on_stop.(caller, tag)
              end
            end)

          load.(tag)
          result = BoundedCall.at_bound(guard, monitor, tag, work)
          {:messages, messages} = Process.info(self(), :messages)
          {result, Process.alive?(guard), messages}
        end)

      result
    end

    defp silent(_caller, _tag), do: :ok

    test "a report already in the mailbox is the result" do
      for report <- [{:ok, :value}, {:error, :crashed}, {:error, :not_started}] do
        assert {^report, false, []} =
                 at_bound_with(&send(self(), {&1, :result, report}), &silent/2)
      end
    end

    test "the guard's answer to the stop is the result" do
      for answer <- [{:ok, :answered}, {:error, :timeout}] do
        assert {^answer, false, []} =
                 at_bound_with(fn _ -> :ok end, &send(&1, {&2, :result, answer}))
      end
    end

    test "a reported start with its report: the report, and the work is not touched" do
      work = spawn(fn -> receive do: (:never -> :ok) end)

      assert {{:ok, :value}, false, []} =
               at_bound_with(
                 fn tag ->
                   send(self(), {tag, :started, work, :plain})
                   send(self(), {tag, :result, {:ok, :value}})
                 end,
                 &silent/2
               )

      assert Process.alive?(work)
      Process.exit(work, :kill)
    end

    test "a guard that dies without a report: crashed, and the reported work is ended" do
      work = spawn(fn -> receive do: (:never -> :ok) end)
      ref = Process.monitor(work)
      _ = Process.info(work, :monitored_by)

      assert {{:error, :crashed}, false, []} =
               at_bound_with(&send(self(), {&1, :started, work, :plain}), &silent/2)

      assert_receive {:DOWN, ^ref, :process, ^work, :killed}, @bound
    end

    test "a guard that ignores the stop is killed after the second bound" do
      work = spawn(fn -> receive do: (:never -> :ok) end)
      ref = Process.monitor(work)
      started = System.monotonic_time(:millisecond)

      assert {{:error, :timeout}, false, []} =
               at_bound_with(fn _ -> :ok end, :ignore, {work, :plain})

      assert System.monotonic_time(:millisecond) - started < 10_000
      assert_receive {:DOWN, ^ref, :process, ^work, :killed}, @bound
    end

    test "past the second bound the work is killed before the guard" do
      # The claim is the caller's own order: it sees the work's :DOWN before
      # it kills the guard. Both are timestamped by one tracer (the test);
      # the guard's exit is caused by the kill sent after that :DOWN.
      test = self()
      work = spawn(fn -> receive do: (:never -> :ok) end)

      {_, {result, guard}, _, _, _} =
        in_caller(fn ->
          tag = make_ref()

          # A guard that ignores the stop.
          {guard, monitor} = spawn_monitor(fn -> receive do: (:never -> :ok) end)

          1 = :erlang.trace(self(), true, [:receive, :monotonic_timestamp, {:tracer, test}])
          1 = :erlang.trace(guard, true, [:procs, :monotonic_timestamp, {:tracer, test}])
          result = BoundedCall.at_bound(guard, monitor, tag, {work, :plain})
          {result, guard}
        end)

      ref = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^ref}, @bound
      events = caller_and_guard_events(guard, work)

      assert result == {:error, :timeout}
      refute Process.alive?(work)
      assert [{:work_down, down_at}, {:guard_exit, exit_at}] = events
      assert down_at < exit_at
    end

    test "every message of the attempt, of any shape, is flushed" do
      assert {{:ok, :value}, false, []} =
               at_bound_with(
                 fn tag ->
                   send(self(), {tag})
                   send(self(), {tag, :odd, 1, 2, 3})
                 end,
                 &send(&1, {&2, :result, {:ok, :value}})
               )
    end

    test "a report for another tag is left alone" do
      other = make_ref()

      assert {{:error, :timeout}, false, [{^other, :result, {:ok, :other}}]} =
               at_bound_with(
                 fn _tag -> send(self(), {other, :result, {:ok, :other}}) end,
                 &send(&1, {&2, :result, {:error, :timeout}})
               )
    end
  end

  test "a call returns only after the processes it spawned have ended", %{sup: sup} do
    test = self()

    tracer =
      spawn(fn ->
        loop = fn loop, pids ->
          receive do
            {:trace, _, :spawn, pid, _} ->
              loop.(loop, [pid | pids])

            {:trace, _, _, _, _} ->
              loop.(loop, pids)

            {:trace, _, _, _} ->
              loop.(loop, pids)

            {:get, from} ->
              send(from, {:spawned, pids})
              loop.(loop, pids)
          end
        end

        loop.(loop, [])
      end)

    for v <- variants() do
      caller =
        spawn(fn ->
          receive do: (:go -> :ok)

          for _ <- 1..300 do
            # Every return, whatever its result: bound 0 meets the start.
            _ = BoundedCall.run(fn -> :value end, 0, opts(v, sup))
            ref = :erlang.trace_delivered(:all)
            receive do: ({:trace_delivered, :all, ^ref} -> :ok)
            send(tracer, {:get, self()})

            receive do: ({:spawned, pids} ->
                           send(test, {:alive, Enum.filter(pids, &Process.alive?/1)}))
          end

          send(test, :done)
        end)

      1 = :erlang.trace(caller, true, [:procs, :set_on_spawn, {:tracer, tracer}])
      send(caller, :go)
      assert_receive :done, @bound
      alive = collect_alive()
      assert alive == [], "#{v}: #{inspect(alive, limit: 5)}"
    end

    Process.exit(tracer, :kill)
  end

  defp collect_alive do
    receive do
      {:alive, pids} -> pids ++ collect_alive()
    after
      0 -> []
    end
  end

  test "the waiting work ends on a silent guard's :DOWN" do
    test = self()
    tag = make_ref()
    guard = spawn(fn -> receive do: (:exit -> :ok) end)
    work = spawn(fn -> BoundedCall.work(guard, tag, fn -> send(test, :ran) end, [test]) end)
    ref = Process.monitor(work)
    wait_until(fn -> Process.info(work, :status) == {:status, :waiting} end)
    # The guard never sends the go and exits :normal, which the link ignores.
    send(guard, :exit)
    assert_receive {:DOWN, ^ref, :process, ^work, :normal}, 5_000
    refute_received :ran
  end

  test "callers when the caller's $callers is not a list" do
    {caller, result, _, _, _} =
      in_caller(fn ->
        Process.put(:"$callers", nil)
        BoundedCall.run(fn -> Process.get(:"$callers") end, 1_000)
      end)

    assert result == {:ok, [caller]}
  end

  # E-1: a start reply that names another live process is not this call's work.
  test "supervised: a reply naming a foreign live process" do
    test = self()
    other = spawn(fn -> receive do: (:never -> :ok) end)

    sup =
      claiming(fn ->
        receive do
          {:"$gen_call", from, {:start_task, args, _, _}} ->
            Process.flag(:trap_exit, true)
            {:ok, child} = apply(Task.Supervised, :start_link, args)
            send(test, {:child, child})
            GenServer.reply(from, {:ok, other})
        end

        answer_not_found()
      end)

    started = System.monotonic_time(:millisecond)

    {_, result, mailbox, monitors, true} =
      in_caller(
        fn -> BoundedCall.run(fn -> send(test, :ran) end, @bound, supervisor: sup) end,
        true
      )

    assert result == {:error, :not_started}
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert {mailbox, monitors} == {[], []}
    assert_received {:child, child}
    refute Process.alive?(child)
    refute_received :ran
    assert Process.alive?(other)
    assert Process.info(other, :messages) == {:messages, []}
    Process.exit(other, :kill)
  end

  # A supervisor that reads the start function's environment can forge the
  # identification message for a process it does not control; the guard also
  # requires the work's link, so that process is never taken as the work, and
  # every wait stays bounded.
  test "supervised: a forged identification is not taken" do
    test = self()
    victim = spawn(fn -> receive do: (:never -> :ok) end)

    sup =
      claiming(fn ->
        receive do
          {:"$gen_call", from,
           {:start_task, [_owner, _callers, {:erlang, :apply, [body, []]}], _, _}} ->
            {:env, env} = Function.info(body, :env)
            guard = Enum.find(env, &is_pid/1)
            tag = Enum.find(env, &is_reference/1)
            send(guard, {tag, :work, victim})
            GenServer.reply(from, {:ok, victim})
        end

        answer_not_found()
      end)

    started = System.monotonic_time(:millisecond)

    {_, result, mailbox, monitors, true} =
      in_caller(fn -> BoundedCall.run(fn -> send(test, :ran) end, 200, supervisor: sup) end, true)

    assert result == {:error, :not_started}
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert {mailbox, monitors} == {[], []}
    refute_received :ran
    assert Process.alive?(victim)
    assert Process.info(victim, :messages) == {:messages, []}
    Process.exit(victim, :kill)
  end

  # E-2: the guard watches the work through a monitor the work cannot remove.
  test "a fun that removes its links still reports and ends", %{sup: sup} do
    for v <- variants() do
      {_, {result, elapsed, alive}, _, _, _} =
        in_caller(fn ->
          caller = self()
          started = System.monotonic_time(:millisecond)

          result =
            BoundedCall.run(
              fn ->
                send(caller, {:work, self()})
                {:links, links} = Process.info(self(), :links)
                Enum.each(links, &Process.unlink/1)
                :ending
              end,
              10_000,
              opts(v, sup)
            )

          elapsed = System.monotonic_time(:millisecond) - started
          work = receive do: ({:work, work} -> work)
          {result, elapsed, Process.alive?(work)}
        end)

      assert result == {:ok, :ending}, inspect(v)
      assert elapsed < 2_000, "#{v}: #{elapsed} ms"
      refute alive
      if v == :supervised, do: assert(Task.Supervisor.children(sup) == [])
    end
  end

  ## Third review of #1314 (findings by reading at e6d7eb42), as probes

  test "trapping_work_ends_on_guard_death", %{sup: sup} do
    test = self()

    for v <- variants() do
      fun = fn ->
        Process.flag(:trap_exit, true)
        send(test, {:entered, self(), guard_of(self())})
        receive do: (:never -> :ok)
      end

      caller = start_caller(fn -> BoundedCall.run(fun, @bound, opts(v, sup)) end, false)
      assert_receive {:entered, work, guard}, @bound
      ref = Process.monitor(work)
      Process.exit(guard, :kill)
      assert {_, {:error, :crashed}, _, _, _} = await_caller(caller)
      assert_receive {:DOWN, ^ref, :process, ^work, _}, 5_000
      if v == :supervised, do: wait_until(fn -> Task.Supervisor.children(sup) == [] end)
    end
  end

  # A stand-in that starts the child on `real` and holds its answer until the
  # test sends :reply.
  defp holding_start(test, real) do
    claiming(fn ->
      receive do
        {:"$gen_call", from, {:start_task, _, _, _} = start} ->
          {:ok, child} = GenServer.call(real, start)
          send(test, {:held_start, self(), child})
          receive do: (:reply -> GenServer.reply(from, {:ok, child}))
      end

      forward(real)
    end)
  end

  test "caller_death_during_a_pending_start" do
    test = self()
    real = start_supervised!({Task.Supervisor, max_children: 1}, id: :pending)
    sup = holding_start(test, real)
    caller = spawn(fn -> BoundedCall.run(fn -> send(test, :ran) end, 200, supervisor: sup) end)
    assert_receive {:held_start, ^sup, child}, @bound
    wait_until(fn -> Process.info(child, :status) == {:status, :waiting} end)
    # The guard is the one process the child monitors (P8b).
    {:monitors, [process: guard]} = Process.info(child, :monitors)
    _ = real
    guard_ref = Process.monitor(guard)
    child_ref = Process.monitor(child)
    Process.exit(caller, :kill)
    # Through and beyond the caller's bound, with the start's answer still held.
    assert_receive {:DOWN, ^guard_ref, :process, ^guard, _}, 2_000
    assert_receive {:DOWN, ^child_ref, :process, ^child, _}, 2_000
    send(sup, :reply)
    refute_receive :ran, 200
    wait_until(fn -> Task.Supervisor.children(real) == [] end)
  end

  defmodule BlockingVia do
    @moduledoc false
    # whereis_name/1 waits for the test's :resolve before it answers.
    def whereis_name({test, sup}) do
      send(test, {:lookup, self()})
      receive do: (:resolve -> sup)
    end
  end

  test "no_go_after_the_deadline" do
    test = self()
    sup = start_supervised!({Task.Supervisor, max_children: 10}, id: :deadline)
    name = {:via, BlockingVia, {test, sup}}

    caller =
      spawn(fn ->
        send(test, {:result, BoundedCall.run(fn -> send(test, :ran) end, 50, supervisor: name)})
      end)

    assert_receive {:lookup, helper}, @bound
    # The lookup runs in the guard's start helper; the guard is its one link.
    {:links, [guard]} = Process.info(helper, :links)
    ref = Process.monitor(guard)
    :erlang.suspend_process(caller)
    started = System.monotonic_time(:millisecond)
    wait_until(fn -> System.monotonic_time(:millisecond) - started > 200 end)
    send(helper, :resolve)
    # The guard itself ends while the caller cannot enforce its bound.
    assert_receive {:DOWN, ^ref, :process, ^guard, _}, @bound
    :erlang.resume_process(caller)
    assert_receive {:result, result}, @bound
    refute_received :ran
    assert result == {:error, :timeout}
  end

  test "helper_death_during_the_start" do
    test = self()
    real = start_supervised!({Task.Supervisor, max_children: 1}, id: :helper_death)

    # A stand-in that starts the child on `real`, reports the start's caller
    # (the helper) and holds the answer.
    sup =
      claiming(fn ->
        receive do
          {:"$gen_call", {helper, _}, {:start_task, _, _, _} = start} ->
            {:ok, child} = GenServer.call(real, start)
            send(test, {:helper, helper, child})
            forward_reporting(test, real)
        end
      end)

    caller =
      start_caller(
        fn -> BoundedCall.run(fn -> send(test, :ran) end, @bound, supervisor: sup) end,
        true
      )

    assert_receive {:helper, helper, child}, @bound
    wait_until(fn -> Process.info(child, :status) == {:status, :waiting} end)
    Process.exit(helper, :kill)
    assert {_, {:error, :not_started}, [], [], true} = await_caller(caller)
    refute Process.alive?(child)
    refute_received :ran
    # The guard kept the supervisor the helper had resolved and released the
    # child there before the return.
    assert_received {:terminate_child, ^child}
    wait_until(fn -> Task.Supervisor.children(real) == [] end)
    Process.exit(sup, :kill)
  end

  defp forward_reporting(test, real) do
    receive do
      {:"$gen_call", from, {:terminate_child, pid} = call} ->
        send(test, {:terminate_child, pid})
        GenServer.reply(from, GenServer.call(real, call))

      {:"$gen_call", from, call} ->
        GenServer.reply(from, GenServer.call(real, call))
    end

    forward_reporting(test, real)
  end

  # With the caller gone too, nobody but the link ends a work whose guard dies.
  test "the work ends through its link when its guard and caller die together", %{sup: sup} do
    test = self()

    for v <- variants() do
      caller = spawn(fn -> BoundedCall.run(held(test), @bound, opts(v, sup)) end)
      assert_receive {:held, work, guard}, @bound
      ref = Process.monitor(work)
      # Wait for work to commit the test process's monitor before guard sends a linked :killed exit.
      _ = Process.info(work, :monitored_by)
      # The suspended caller cannot end the work itself.
      :erlang.suspend_process(caller)
      Process.exit(guard, :kill)
      assert_receive {:DOWN, ^ref, :process, ^work, :killed}, 5_000
      Process.exit(caller, :kill)
      if v == :supervised, do: wait_until(fn -> Task.Supervisor.children(sup) == [] end)
    end
  end

  test "the caller's end of the work leaves no trace and releases once", %{sup: sup} do
    test = self()

    fun = fn ->
      Process.flag(:trap_exit, true)
      send(test, {:entered, self(), guard_of(self())})
      receive do: (:never -> :ok)
    end

    caller = start_caller(fn -> BoundedCall.run(fun, @bound, supervisor: sup) end, true)
    assert_receive {:entered, work, guard}, @bound
    Process.exit(guard, :kill)
    assert {_, {:error, :crashed}, [], [], true} = await_caller(caller)
    refute Process.alive?(work)
    assert Task.Supervisor.children(sup) == []
  end

  ## Third review round of #1314 (becad7ac), and the closed guards' cases

  defmodule SaslCapture do
    @moduledoc false
    # A :logger handler that sends each event to the test process.
    def log(event, %{config: %{to: pid}}), do: send(pid, {:log_event, event})
  end

  # Runs `fun` with SASL reports reaching a capturing handler, as on a host with
  # handle_sasl_reports: true, and returns the events of the [:otp, :sasl]
  # domain that it saw.
  defp sasl_events(fun) do
    # Elixir's Logger drops SASL reports in its :logger_translator primary
    # filter unless handle_sasl_reports is true; let them through meanwhile.
    %{filters: filters} = :logger.get_primary_config()
    {_, {filter_fun, config}} = List.keyfind(filters, :logger_translator, 0)
    :ok = :logger.remove_primary_filter(:logger_translator)
    :ok = :logger.add_primary_filter(:logger_translator, {filter_fun, %{config | sasl: true}})

    :ok =
      :logger.add_handler(:bounded_call_sasl, SaslCapture, %{config: %{to: self()}, level: :all})

    try do
      fun.()
      # Let the supervisor read the work's exit before the handler goes.
      Process.sleep(200)
    after
      :logger.remove_handler(:bounded_call_sasl)
      :logger.remove_primary_filter(:logger_translator)
      :logger.add_primary_filter(:logger_translator, {filter_fun, config})
    end

    collect_sasl()
  end

  defp collect_sasl do
    receive do
      {:log_event, %{meta: %{domain: [:otp, :sasl | _]}} = event} -> [event | collect_sasl()]
      {:log_event, _} -> collect_sasl()
    after
      0 -> []
    end
  end

  test "supervised: a timeout and a caller death leave no supervisor report" do
    sup = start_supervised!({Task.Supervisor, []}, id: :sasl)
    test = self()

    events =
      sasl_events(fn ->
        fun = fn ->
          Process.flag(:trap_exit, true)
          send(test, :entered)
          receive do: (:never -> :ok)
        end

        assert BoundedCall.run(fun, 100, supervisor: sup) == {:error, :timeout}
        assert_received :entered

        caller = spawn(fn -> BoundedCall.run(fun, @bound, supervisor: sup) end)
        assert_receive :entered, @bound
        Process.exit(caller, :kill)
        wait_until(fn -> Task.Supervisor.children(sup) == [] end)
      end)

    assert events == []
  end

  test "supervised: the caller's own release after a guard death has the second bound" do
    test = self()
    sup = start_supervised!({Task.Supervisor, []}, id: :silent_release)
    started = System.monotonic_time(:millisecond)

    caller =
      spawn(fn -> send(test, {:result, BoundedCall.run(held(test), 1_000, supervisor: sup)}) end)

    assert_receive {:held, work, guard}, @bound
    :sys.suspend(sup)
    Process.exit(guard, :kill)
    assert_receive {:result, {:error, :crashed}}, 8_000
    assert System.monotonic_time(:millisecond) - started < 8_000
    refute Process.alive?(work)
    :sys.resume(sup)
    ref = Process.monitor(caller)
    assert_receive {:DOWN, ^ref, :process, ^caller, _}, @bound
    wait_until(fn -> Task.Supervisor.children(sup) == [] end)
  end

  test "the guard's own deadline ends the work when the caller cannot act", %{sup: sup} do
    test = self()

    for v <- variants() do
      caller =
        spawn(fn -> send(test, {:result, BoundedCall.run(held(test), 200, opts(v, sup))}) end)

      assert_receive {:held, work, _guard}, @bound
      ref = Process.monitor(work)
      :erlang.suspend_process(caller)
      # The suspended caller sends no stop; the guard's deadline ends the work.
      assert_receive {:DOWN, ^ref, :process, ^work, _}, 5_000
      :erlang.resume_process(caller)
      assert_receive {:result, {:error, :timeout}}, @bound
    end
  end

  defmodule TrappingVia do
    @moduledoc false
    # A whereis_name/1 that traps exits and never answers.
    def whereis_name(test) do
      Process.flag(:trap_exit, true)
      send(test, {:lookup, self()})
      receive do: (:never -> :ok)
    end
  end

  test "a lookup that traps exits does not outlive the call" do
    test = self()
    result = BoundedCall.run(fn -> send(test, :ran) end, 200, supervisor: {:via, TrappingVia, test})
    assert result == {:error, :timeout}
    assert_received {:lookup, helper}
    ref = Process.monitor(helper)
    assert_receive {:DOWN, ^ref, :process, ^helper, _}, 5_000
    refute_received :ran
  end

  test "supervised: a supervisor with a deprecated restart default still starts the work" do
    log =
      capture_log(fn ->
        sup = start_supervised!({Task.Supervisor, restart: :transient}, id: :deprecated)
        assert BoundedCall.run(fn -> :ran end, 1_000, supervisor: sup) == {:ok, :ran}
        assert Task.Supervisor.children(sup) == []
      end)

    _ = log
  end

  # The start function a supervisor receives holds the work's tag and the
  # caller's pid, but not the caller's own tag: a report forged from them is
  # not taken.
  test "supervised: reports forged to the caller are not taken" do
    test = self()
    victim = spawn(fn -> receive do: (:never -> :ok) end)

    sup =
      claiming(fn ->
        receive do
          {:"$gen_call", _from,
           {:start_task, [_owner, _callers, {:erlang, :apply, [body, []]}], _, _}} ->
            {:env, env} = Function.info(body, :env)
            tag = Enum.find(env, &is_reference/1)
            [caller | _] = Enum.find(env, &is_list/1)
            send(caller, {tag, :result, {:ok, :forged}})
            send(caller, {tag, :started, victim, :plain})
            send(test, :forged)
            receive do: (:never -> :ok)
        end
      end)

    {_, result, mailbox, _, _} =
      in_caller(fn -> BoundedCall.run(fn -> send(test, :ran) end, 200, supervisor: sup) end, true)

    assert_received :forged
    assert result == {:error, :timeout}
    assert mailbox == []
    refute_received :ran
    assert Process.alive?(victim)
    assert Process.info(victim, :messages) == {:messages, []}
    Process.exit(victim, :kill)
    Process.exit(sup, :kill)
  end

  test "supervised: a work that ends before it identifies itself ends the wait at once" do
    test = self()
    sup = start_kill_reply(test)
    started = System.monotonic_time(:millisecond)

    assert BoundedCall.run(fn -> send(test, :ran) end, 3_000, supervisor: sup) ==
             {:error, :not_started}

    assert System.monotonic_time(:millisecond) - started < 1_000
    refute_received :ran
  end

  # The guard reports an answer as soon as the work has ended and releases the
  # slot afterwards, so a release blocked past the second bound does not turn
  # the answer into a timeout.
  test "supervised: an answer is kept when the release after it is cut" do
    sup = start_supervised!({Task.Supervisor, []}, id: :held_release)

    fun = fn ->
      :sys.suspend(sup)
      :answer
    end

    started = System.monotonic_time(:millisecond)
    assert BoundedCall.run(fun, 300, supervisor: sup) == {:ok, :answer}
    assert System.monotonic_time(:millisecond) - started < 8_000
    :sys.resume(sup)
    wait_until(fn -> Task.Supervisor.children(sup) == [] end)
  end

  ## Fourth round of #1314 (be75c092): the supervisor path

  test "supervised: a suspended supervisor does not keep the work past the bound" do
    test = self()
    sup = start_supervised!({Task.Supervisor, []}, id: :suspended_stop)

    trapping = fn ->
      Process.flag(:trap_exit, true)
      send(test, {:held, self(), guard_of(self())})
      receive do: (:go -> :done)
    end

    # At the bound: the stop goes through the suspended supervisor, which
    # cannot end the work; the guard kills it 500 ms after asking. Kill
    # bound: the work ends within 2,500 ms of the call. Return bound: run
    # returns within the 5,000 ms second bound (the guard's release waits on
    # the suspended supervisor until its cleanup bound, 3,000 ms past the
    # deadline).
    started = System.monotonic_time(:millisecond)

    caller =
      spawn(fn -> send(test, {:result, BoundedCall.run(trapping, 300, supervisor: sup)}) end)

    assert_receive {:held, work, _guard}, @bound
    ref = Process.monitor(work)
    :sys.suspend(sup)
    assert_receive {:DOWN, ^ref, :process, ^work, :killed}, 2_500
    assert System.monotonic_time(:millisecond) - started < 2_500
    assert_receive {:result, {:error, :timeout}}, 6_000
    assert System.monotonic_time(:millisecond) - started < 300 + 5_000 + 500

    # On the caller's death, the same kill bound from the death.
    :sys.resume(sup)
    caller2 = spawn(fn -> BoundedCall.run(trapping, @bound, supervisor: sup) end)
    assert_receive {:held, work2, _guard2}, @bound
    ref2 = Process.monitor(work2)
    :sys.suspend(sup)
    killed = System.monotonic_time(:millisecond)
    Process.exit(caller2, :kill)
    assert_receive {:DOWN, ^ref2, :process, ^work2, :killed}, 2_500
    assert System.monotonic_time(:millisecond) - killed < 2_500
    :sys.resume(sup)
    wait_until(fn -> Task.Supervisor.children(sup) == [] end)
    _ = caller
  end

  test "supervised: an answer queued behind the stop survives a suspended supervisor" do
    test = self()
    sup = start_supervised!({Task.Supervisor, []}, id: :queued_answer)

    fun = fn ->
      send(test, {:held, self(), guard_of(self())})
      receive do: (:go -> :x)
    end

    spawn(fn -> send(test, {:result, BoundedCall.run(fun, 100, supervisor: sup)}) end)
    assert_receive {:held, work, guard}, @bound
    :erlang.suspend_process(guard)
    wait_until(fn -> stop_queued?(guard) end)
    ref = Process.monitor(work)
    send(work, :go)
    assert_receive {:DOWN, ^ref, :process, ^work, _}, @bound
    :sys.suspend(sup)
    :erlang.resume_process(guard)
    assert_receive {:result, {:ok, :x}}, 8_000
    :sys.resume(sup)
    wait_until(fn -> Task.Supervisor.children(sup) == [] end)
  end

  test "a lookup that traps exits ends when the guard is killed from outside" do
    test = self()

    caller =
      start_caller(
        fn ->
          BoundedCall.run(fn -> send(test, :ran) end, @bound, supervisor: {:via, TrappingVia, test})
        end,
        true
      )

    assert_receive {:lookup, helper}, @bound
    {:links, [guard]} = Process.info(helper, :links)
    ref = Process.monitor(helper)
    Process.exit(guard, :kill)
    assert {_, {:error, :crashed}, [], [], true} = await_caller(caller)
    assert_receive {:DOWN, ^ref, :process, ^helper, _}, 5_000
    refute_received :ran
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

  test "R11-3: supervised deadline during child identification returns {:error, :timeout}, not :not_started" do
    test = self()
    real = start_supervised!({Task.Supervisor, max_children: 1}, id: :identify_timeout)

    # Stand-in supervisor returns {:ok, pid} from Task.Supervisor at once, but pauses
    # the child process before it executes `body` (before linking or sending {tag, :work, pid}).
    sup =
      claiming(fn ->
        receive do
          {:"$gen_call", from,
           {:start_task, [owner, callers, {:erlang, :apply, [body, []]}], opts, link_opts}} ->
            held_body = fn ->
              send(test, {:spawned_paused, self()})

              receive do
                :release_body -> apply(body, [])
              end
            end

            {:ok, child} =
              GenServer.call(
                real,
                {:start_task, [owner, callers, {:erlang, :apply, [held_body, []]}], opts, link_opts}
              )

            GenServer.reply(from, {:ok, child})
        end

        forward(real)
      end)

    {caller, caller_ref} =
      spawn_monitor(fn ->
        send(test, {:done, BoundedCall.run(fn -> send(test, :ran) end, 30, supervisor: sup)})
      end)

    assert_receive {:spawned_paused, child}, @bound
    assert_receive {:done, result}, @bound
    assert result == {:error, :timeout}
    # Release the paused child: it enters body, sees guard is gone, and exits without running fun.
    ref = Process.monitor(child)
    send(child, :release_body)
    assert_receive {:DOWN, ^ref, :process, ^child, _}, @bound
    refute_received :ran
    wait_until(fn -> Task.Supervisor.children(real) == [] end)
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}, @bound
  end
end
