# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_batch_test_helper.exs", __DIR__)

defmodule Elzoo.AiBatchDeadlineTest do
  # The total deadline of each provider call (`total_timeout_ms`): submit and
  # cancel through the EffectIntent owner on the volatile Memory store, status
  # and results in the test process. Scripted test provider; no database.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Elzoo.AiBatch
  alias Elzoo.AiBatch.{Conformance, Join, Sink, Staging}
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost
  alias Elzoo.DurableLog.Memory

  @secret "sk-test-SECRET-b77"
  @model "test-model"
  @job %{provider: "test", provider_job_id: "job-1", submitted_at: 1}

  setup do
    staging = start_supervised!({Staging, []})
    %{intents: start_supervised!({Task.Supervisor, name: nil}, id: :intent), staging: staging}
  end

  defp config(ctx, respond, bounds \\ Conformance.deadline_options()) do
    {:ok, c} =
      AiBatch.configure(
        [
          submit_binding: Elzoo.AiBatch.TestSubmitBinding,
          cancel_binding: Elzoo.AiBatch.TestCancelBinding,
          tenant: "tenant-a",
          provider: Elzoo.AiBatch.TestProvider,
          provider_config: %{parent: self(), respond: respond},
          credentials: fn -> {:ok, @secret} end,
          submissions: {Staging, ctx.staging},
          models: [@model],
          max_output_tokens: 1000,
          sink: Sink.to_pid(self())
        ] ++ bounds
      )

    c
  end

  defp owner(binding, c, a, ctx) do
    memory =
      start_supervised!({Memory, fold: Intent.fold(binding), limits: Intent.limits()},
        id: make_ref()
      )

    host =
      start_supervised!({Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
        id: make_ref()
      )

    {:ok, pid} =
      Intent.start_link(
        binding: binding,
        identity: a.identity,
        arguments: a.arguments,
        deadline: a.deadline,
        clock: fn -> 100 end,
        store: Memory.store(memory),
        host: {StoreHost, %{store: Memory.store(host), authorize: fn _, _ -> :fresh end}},
        task_supervisor: ctx.intents,
        adapter_context: c,
        allow_volatile: true
      )

    pid
  end

  # Dispatches one write; returns {delivery, elapsed ms from :dispatch}.
  defp write(:submit, c, ctx, ref) do
    {:ok, a} =
      AiBatch.admit_submit(
        c,
        Conformance.submit_declaration(Conformance.submission(@model), ref, 10_000)
      )

    :ok = Staging.put(ctx.staging, a)
    once(:submit, dispatch(owner(c.submit_binding, c, a, ctx), a.key))
  end

  defp write(:cancel, c, ctx, ref) do
    {:ok, a} = AiBatch.admit_cancel(c, Conformance.cancel_declaration(@job, ref, 10_000))
    once(:cancel, dispatch(owner(c.cancel_binding, c, a, ctx), a.key))
  end

  defp dispatch(pid, key) do
    started = System.monotonic_time(:millisecond)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {AiBatch, ^key, delivery}, 10_000
    {delivery, System.monotonic_time(:millisecond) - started}
  end

  defp read(:status, c), do: once(:status, timed(fn -> AiBatch.status(c, @job) end))

  defp read(:results, c),
    do: once(:results, timed(fn -> AiBatch.results(c, @job, 0, join(c)) end))

  # One request: every write and read calls the provider callback exactly once.
  defp once(op, result) do
    assert calls(op) == 1, "#{op} called the provider other than once"
    result
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  defp join(c) do
    {:ok, j} =
      Join.new(c, Elzoo.AiText.Request.canonical(Conformance.submission(@model)))

    j
  end

  defp calls(op) do
    receive do
      {:call, ^op, _} -> 1 + calls(op)
    after
      0 -> 0
    end
  end

  defp caller do
    receive do
      {:caller, pid} -> pid
    after
      0 -> nil
    end
  end

  defp stall(test) do
    fn _op, _arg ->
      send(test, {:caller, self()})
      Process.sleep(20_000)
      {:failure, :provider_error, %{}}
    end
  end

  defp answer(:submit, _), do: {:ok, %{provider_job_id: "job-1", orphans: []}}
  defp answer(:cancel, _), do: {:ok, :ending}
  defp answer(:status, _), do: {:ok, :ending}
  defp answer(:results, _), do: {:ok, %{lines: [], done: false}}

  @ops [
    {:submit_stall, :submit},
    {:cancel_stall, :cancel},
    {:status_stall, :status},
    {:results_stall, :results}
  ]

  test "B1 each of the four provider calls that never returns ends at total_timeout_ms; its process is dead; the kit check passes",
       ctx do
    assert Enum.map(@ops, &elem(&1, 0)) == Conformance.deadline_scenarios()

    for {id, op} <- @ops do
      c = config(ctx, stall(self()))

      {observed, elapsed} =
        if op in [:submit, :cancel],
          do: write(op, c, ctx, "stall-#{op}"),
          else: read(op, c)

      # write/4 and read/2 asserted exactly one provider call (once/2).
      pid = caller()
      assert is_pid(pid) and not Process.alive?(pid), inspect(id)
      assert elapsed >= 2_000, inspect({id, elapsed})

      assert :ok ==
               Conformance.check_deadline(id, observed, 1, %{
                 elapsed_ms: elapsed,
                 exchange_stopped: not Process.alive?(pid)
               })
    end
  end

  test "B2 the overrun results: submit unknown{timeout} with no orphans and the timeout failure, cancel unknown{timeout}, both reads {:error, :timeout}",
       ctx do
    c = config(ctx, stall(self()))
    assert {{:outcome, _, {:unknown, :timeout, %{orphans: []}}}, _} = write(:submit, c, ctx, "s")
    assert {{:outcome, _, {:unknown, :timeout}}, _} = write(:cancel, c, ctx, "c")
    assert {{:error, :timeout}, _} = read(:status, c)
    assert {{:error, :timeout}, _} = read(:results, c)

    {:ok, a} =
      AiBatch.admit_submit(
        c,
        Conformance.submit_declaration(Conformance.submission(@model), "direct", 10_000)
      )

    :ok = Staging.put(ctx.staging, a)

    assert {:error, :timeout, :ai_batch} ==
             Elzoo.AiBatch.SubmitAdapter.send_effect(%{
               context: c,
               key: a.key,
               attempt_id: "att-1",
               arguments: a.arguments,
               binding: Elzoo.AiBatch.TestSubmitBinding.__effect_intent_binding__().digest
             })

    assert calls(:submit) == 1
  end

  test "B3 a results call that drips below the receive timeout is still ended by the total bound; nothing runs after it",
       ctx do
    test = self()

    drip = fn :results, _ ->
      send(test, {:caller, self()})

      Stream.repeatedly(fn ->
        Process.sleep(Conformance.drip_interval_ms()) && send(test, :tick)
      end)
      |> Stream.run()
    end

    {result, elapsed} = read(:results, config(ctx, drip))
    assert result == {:error, :timeout}
    assert elapsed <= 3_000
    refute Process.alive?(caller())
    flush_ticks()
    refute_receive :tick, 3 * Conformance.drip_interval_ms()
  end

  defp flush_ticks do
    receive do
      :tick -> flush_ticks()
    after
      0 -> :ok
    end
  end

  test "B4 a caller that traps exits keeps no reply, :DOWN or :EXIT message from a read, answered or overrun",
       ctx do
    Process.flag(:trap_exit, true)

    quick = fn op, arg ->
      Process.sleep(100)
      answer(op, arg)
    end

    for respond <- [quick, stall(self())] do
      c = config(ctx, respond)
      _ = read(:status, c)
      _ = read(:results, c)
      # Let any late signal of the call processes arrive.
      Process.sleep(200)

      {:messages, messages} = Process.info(self(), :messages)

      leftovers =
        Enum.filter(messages, fn
          {:EXIT, _, _} -> true
          {:DOWN, _, _, _, _} -> true
          {ref, _} when is_reference(ref) -> true
          _ -> false
        end)

      assert leftovers == []
      flush()
    end
  after
    Process.flag(:trap_exit, false)
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  test "B5 each provider call that answers within the bound gives its normal result", ctx do
    slow = fn op, arg ->
      Process.sleep(1_500)
      answer(op, arg)
    end

    c = config(ctx, slow)

    assert {{:outcome, _, {:submitted, %{item_count: 4, orphans: []}}}, _} =
             write(:submit, c, ctx, "s")

    assert {{:outcome, _, {:cancelled, :ending}}, _} = write(:cancel, c, ctx, "c")
    assert {{:ok, %{state: :ending}}, _} = read(:status, c)
    assert {{:ok, %{items: [], next: 0}}, _} = read(:results, c)
  end

  test "B6 a raise, throw or exit inside a callback gives today's results (writes: the tag adapter_error); the caller survives; no credential in logs",
       ctx do
    for kind <- [:raise, :throw, :exit] do
      fail = fn _op, _arg ->
        case kind do
          :raise -> raise "boom " <> @secret
          :throw -> throw({:boom, @secret})
          :exit -> exit({:boom, @secret})
        end
      end

      log =
        capture_log([level: :debug], fn ->
          c = config(ctx, fail)

          # The tag adapter_error is Contract outcome unknown{provider_error}.
          assert {{:outcome, _, {:unknown, :provider_error, %{orphans: []}}}, _} =
                   write(:submit, c, ctx, "s-#{kind}")

          assert {{:outcome, _, {:unknown, :provider_error}}, _} =
                   write(:cancel, c, ctx, "c-#{kind}")

          assert {{:error, :provider_error}, _} = read(:status, c)
          assert {{:error, :provider_error}, _} = read(:results, c)
        end)

      refute log =~ @secret
    end

    log = capture_log([level: :debug], fn -> read(:status, config(ctx, stall(self()))) end)
    refute log =~ @secret
  end

  test "B7 total_timeout_ms: 1..3,600,000, default 600,000, no ordering rule against receive_timeout_ms",
       ctx do
    respond = fn _, _ -> {:failure, :provider_error, %{}} end
    assert %{total_timeout_ms: 600_000} = config(ctx, respond, [])
    assert %{total_timeout_ms: 1} = config(ctx, respond, total_timeout_ms: 1)
    assert %{total_timeout_ms: 3_600_000} = config(ctx, respond, total_timeout_ms: 3_600_000)

    assert %{receive_timeout_ms: 600_000, total_timeout_ms: 1_000} =
             config(ctx, respond, receive_timeout_ms: 600_000, total_timeout_ms: 1_000)

    base = [
      submit_binding: Elzoo.AiBatch.TestSubmitBinding,
      cancel_binding: Elzoo.AiBatch.TestCancelBinding,
      tenant: "tenant-a",
      provider: Elzoo.AiBatch.TestProvider,
      provider_config: %{parent: self(), respond: respond},
      credentials: fn -> {:ok, @secret} end,
      submissions: {Staging, ctx.staging},
      models: [@model],
      sink: Sink.to_pid(self())
    ]

    for bad <- [0, 3_600_001, 1.0, :infinity, nil] do
      assert {:error, :configuration} = AiBatch.configure(base ++ [total_timeout_ms: bad])
    end
  end

  test "B8 check_deadline refuses each missing condition and an unknown id" do
    seen = %{elapsed_ms: 2_100, exchange_stopped: true}
    assert :ok == Conformance.check_deadline(:status_stall, {:error, :timeout}, 1, seen)

    assert :ok ==
             Conformance.check_deadline(
               :submit_stall,
               {:outcome, "a", {:unknown, :timeout, %{orphans: []}}},
               1,
               seen
             )

    assert {:error, :status_stall, {:requests, 0}} =
             Conformance.check_deadline(:status_stall, {:error, :timeout}, 0, seen)

    assert {:error, :cancel_stall, :outcome} =
             Conformance.check_deadline(
               :cancel_stall,
               {:outcome, "a", {:unknown, :transport}},
               1,
               seen
             )

    assert {:error, :results_stall, :elapsed} =
             Conformance.check_deadline(:results_stall, {:error, :timeout}, 1, %{
               seen
               | elapsed_ms: 3_001
             })

    assert {:error, :results_stall, :exchange_running} =
             Conformance.check_deadline(:results_stall, {:error, :timeout}, 1, %{
               seen
               | exchange_stopped: false
             })

    assert {:error, :other, :unknown_scenario} =
             Conformance.check_deadline(:other, {:error, :timeout}, 1, seen)

    assert Conformance.drip_interval_ms() < Conformance.deadline_options()[:receive_timeout_ms]
    refute Enum.any?(Conformance.deadline_scenarios(), &(&1 in Conformance.scenarios()))
  end

  test "B9 the reads still return the provider's tag through the bound (no regression)", ctx do
    c = config(ctx, fn :status, _ -> {:failure, :not_found, %{}} end)
    assert {{:error, :not_found}, _} = read(:status, c)
  end

  defp direct_cancel(c, ref) do
    {:ok, a} = AiBatch.admit_cancel(c, Conformance.cancel_declaration(@job, ref, 10_000))

    %{
      context: c,
      key: a.key,
      attempt_id: "att-1",
      arguments: a.arguments,
      binding: Elzoo.AiBatch.TestCancelBinding.__effect_intent_binding__().digest
    }
  end

  defp leftovers do
    {:messages, messages} = Process.info(self(), :messages)

    Enum.filter(messages, fn
      {:EXIT, _, _} -> true
      {:DOWN, _, _, _, _} -> true
      {ref, _} when is_reference(ref) -> true
      _ -> false
    end)
  end

  test "B10 an exit of the callback's process before the bound (a crashed linked process, a kill) is observed: writes deliver adapter_error, reads return provider_error, in a trapping and a non-trapping caller",
       ctx do
    test = self()

    linked_crash = fn _op, _arg ->
      send(test, {:caller, self()})
      spawn_link(fn -> exit({:boom, @secret}) end)
      Process.sleep(20_000)
      {:failure, :provider_error, %{}}
    end

    self_kill = fn _op, _arg ->
      send(test, {:caller, self()})
      Process.exit(self(), :kill)
      Process.sleep(20_000)
      {:failure, :provider_error, %{}}
    end

    for {respond, r} <- [{linked_crash, "lc"}, {self_kill, "sk"}], trap <- [false, true] do
      Process.flag(:trap_exit, trap)
      c = config(ctx, respond)

      log =
        capture_log([level: :debug], fn ->
          # The tag adapter_error is Contract outcome unknown{provider_error}.
          assert {{:outcome, _, {:unknown, :provider_error, %{orphans: []}}}, e1} =
                   write(:submit, c, ctx, "s-#{trap}-#{r}")

          assert {{:outcome, _, {:unknown, :provider_error}}, e2} =
                   write(:cancel, c, ctx, "c-#{trap}-#{r}")

          assert {{:error, :provider_error}, e3} = read(:status, c)
          assert {{:error, :provider_error}, e4} = read(:results, c)
          assert Enum.all?([e1, e2, e3, e4], &(&1 < 1_500)), inspect([e1, e2, e3, e4])
        end)

      refute log =~ @secret
      Process.sleep(100)
      assert leftovers() == []
      assert Process.info(self(), :trap_exit) == {:trap_exit, trap}
      flush()
    end
  after
    Process.flag(:trap_exit, false)
  end

  test "B11 a caller shut down or killed during a read takes the callback's process with it; a trapping caller keeps other EXIT messages",
       ctx do
    test = self()

    for reason <- [:shutdown, :kill, {:shutdown, :host}] do
      c = config(ctx, stall(test))
      reader = spawn(fn -> send(test, {:read, AiBatch.status(c, @job)}) end)
      assert_receive {:caller, callback}, 2_000
      callback_ref = Process.monitor(callback)
      reader_ref = Process.monitor(reader)
      Process.exit(reader, reason)
      expected = if reason == :kill, do: :killed, else: reason
      assert_receive {:DOWN, ^reader_ref, :process, ^reader, ^expected}, 1_000
      assert_receive {:DOWN, ^callback_ref, :process, ^callback, _}, 1_000
      refute_received {:read, _}
      flush()
    end

    # A caller that traps exits: an EXIT from another linked process during the
    # read stays in its mailbox, and the read still ends at the bound.
    Process.flag(:trap_exit, true)
    c = config(ctx, stall(test))
    other = spawn_link(fn -> Process.sleep(200) && exit(:other_boom) end)
    assert {{:error, :timeout}, _} = read(:status, c)
    assert_received {:EXIT, ^other, :other_boom}
    assert Process.info(self(), :trap_exit) == {:trap_exit, true}
  after
    Process.flag(:trap_exit, false)
  end

  test "B12 a cancel write run in a process that traps exits leaves no reply, :DOWN or :EXIT message from the provider call, answered, overrun or crashed",
       ctx do
    test = self()

    for {respond, expected} <- [
          {fn op, arg -> answer(op, arg) end, :ok},
          {stall(test), {:error, :timeout, :ai_batch}},
          {fn _, _ -> exit(:boom) end, {:error, :adapter_error, :ai_batch}}
        ] do
      # Cancel has no submission-store fetch, so every message checked here
      # would come from the bounded provider call.
      c = config(ctx, respond)

      req =
        direct_cancel(c, "trap-#{map_size(%{expected => 1})}-#{System.unique_integer([:positive])}")

      runner =
        spawn(fn ->
          Process.flag(:trap_exit, true)
          result = Elzoo.AiBatch.CancelAdapter.send_effect(req)
          Process.sleep(100)
          {:messages, messages} = Process.info(self(), :messages)
          send(test, {:ran, result, messages, Process.info(self(), :trap_exit)})
        end)

      assert_receive {:ran, result, messages, {:trap_exit, true}}, 5_000
      if expected == :ok, do: assert(is_map(result)), else: assert(result == expected)

      assert Enum.filter(messages, fn
               {:EXIT, _, _} -> true
               {:DOWN, _, _, _, _} -> true
               {ref, _} when is_reference(ref) -> true
               _ -> false
             end) == []

      assert calls(:cancel) == 1
      _ = runner
      flush()
    end
  end

  test "B13 stress (B14 is the design control): an exit signal mid-read kills the caller and the callback; after return it finds no :EXIT; plus a jittered stress",
       ctx do
    test = self()

    # The callback reports :entered and then waits for :go, so the test knows
    # whether the signal comes during the read or after it returned.
    c =
      config(ctx, fn op, arg ->
        send(test, {:entered, self()})

        receive do
          :go -> answer(op, arg)
        end
      end)

    start = fn ->
      spawn(fn ->
        result = AiBatch.status(c, @job)
        {:messages, messages} = Process.info(self(), :messages)
        send(test, {:done, self(), result, messages, Process.info(self(), :trap_exit)})

        receive do
          :never -> :ok
        end
      end)
    end

    # 100 signals during the read: each caller dies with :boom and its
    # callback process dies with it.
    for _ <- 1..100 do
      reader = start.()
      reader_ref = Process.monitor(reader)
      assert_receive {:entered, callback}, 5_000
      callback_ref = Process.monitor(callback)
      Process.exit(reader, :boom)
      assert_receive {:DOWN, ^reader_ref, :process, ^reader, :boom}, 5_000
      assert_receive {:DOWN, ^callback_ref, :process, ^callback, _}, 5_000
      refute_received {:done, ^reader, _, _, _}
    end

    # 100 signals after the read returned: each returns its result with
    # trap-exit false and no :EXIT message, then dies with :boom.
    for _ <- 1..100 do
      reader = start.()
      reader_ref = Process.monitor(reader)
      assert_receive {:entered, callback}, 5_000
      send(callback, :go)
      assert_receive {:done, ^reader, result, messages, trap}, 5_000
      assert result == {:ok, %{state: :ending}}
      assert trap == {:trap_exit, false}
      refute Enum.any?(messages, &match?({:EXIT, _, _}, &1)), inspect(messages)
      Process.exit(reader, :boom)
      assert_receive {:DOWN, ^reader_ref, :process, ^reader, :boom}, 5_000
    end

    # Jittered stress, no threshold: 500 signals 0..2 ms after the start of a
    # read whose callback answers at once; every run either dies with the
    # signal or returns clean.
    quick = config(ctx, fn op, arg -> answer(op, arg) end)

    for i <- 1..500 do
      reader =
        spawn(fn ->
          result = AiBatch.status(quick, @job)
          {:messages, messages} = Process.info(self(), :messages)
          send(test, {:done, self(), result, messages, Process.info(self(), :trap_exit)})
        end)

      reader_ref = Process.monitor(reader)
      spin(rem(i * 37, 2_000))
      Process.exit(reader, :boom)

      receive do
        {:done, ^reader, result, messages, trap} ->
          assert result == {:ok, %{state: :ending}}
          assert trap == {:trap_exit, false}
          refute Enum.any?(messages, &match?({:EXIT, _, _}, &1)), inspect(messages)
          assert_receive {:DOWN, ^reader_ref, :process, ^reader, reason}, 5_000
          # :noproc: it had already ended normally when the monitor was set.
          assert reason in [:normal, :boom, :noproc]

        {:DOWN, ^reader_ref, :process, ^reader, :boom} ->
          :ok
      after
        5_000 -> flunk("run #{i}: no end of the reader")
      end
    end

    flush()
    _ = calls(:status)
  end

  # Busy-waits `us` microseconds (Process.sleep/1 has millisecond steps).
  defp spin(us) do
    until = System.monotonic_time(:microsecond) + us
    spin_until(until)
  end

  defp spin_until(until) do
    if System.monotonic_time(:microsecond) < until, do: spin_until(until), else: :ok
  end

  test "B14 the caller is never linked to the call and its trap-exit flag is never changed during the call, for each operation",
       ctx do
    test = self()

    observe = fn op, arg ->
      [caller | _] = Process.get(:"$callers")
      {:links, links} = Process.info(caller, :links)
      send(test, {:seen, op, caller, Process.info(caller, :trap_exit), self() in links})
      answer(op, arg)
    end

    c = config(ctx, observe)
    _ = write(:submit, c, ctx, "b14-s")
    _ = write(:cancel, c, ctx, "b14-c")
    _ = read(:status, c)
    _ = read(:results, c)

    for op <- [:submit, :cancel, :status, :results] do
      assert_received {:seen, ^op, caller, trap, linked?}
      assert is_pid(caller)
      assert trap == {:trap_exit, false}, inspect(op)
      refute linked?, inspect(op)
    end
  end

  # A callback that reports :entered and blocks until :go.
  defp blocking_config(ctx, test) do
    config(ctx, fn op, arg ->
      send(test, {:entered, self()})

      receive do
        :go -> answer(op, arg)
      end
    end)
  end

  # Runs `fun` as a task of `sup`, as the EffectIntent owner runs a send, and
  # returns {task, callback process, guard}; the guard is the one process the
  # task monitors.
  defp run_under(sup, fun) do
    test = self()
    task = Task.Supervisor.async_nolink(sup, fn -> send(test, {:ran, fun.()}) end)
    assert_receive {:entered, callback}, 5_000
    {:monitors, [{:process, guard}]} = Process.info(task.pid, :monitors)
    {task.pid, callback, guard}
  end

  test "B15 invariant, write: when the Task.Supervisor that owns a cancel send has stopped (Supervisor.stop), the callback's process is dead; the stop waits for a delayed guard",
       ctx do
    test = self()
    c = blocking_config(ctx, test)
    req = direct_cancel(c, "b15")
    {:ok, sup} = Task.Supervisor.start_link()

    {_task, callback, guard} =
      run_under(sup, fn -> Elzoo.AiBatch.CancelAdapter.send_effect(req) end)

    :erlang.suspend_process(guard)

    spawn(fn ->
      Process.unlink(sup)
      :ok = Supervisor.stop(sup)
      send(test, {:stopped, Process.alive?(callback)})
    end)

    refute_receive {:stopped, _}, 300
    assert Process.alive?(callback)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000
    flush()
  end

  test "B16 invariant, read: when the Task.Supervisor that owns a reader stops because its parent was killed, the callback's process is dead by the supervisor's :DOWN",
       ctx do
    test = self()
    c = blocking_config(ctx, test)

    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link()
        send(test, {:sup, sup})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:sup, sup}, 5_000
    {_task, callback, guard} = run_under(sup, fn -> AiBatch.status(c, @job) end)
    :erlang.suspend_process(guard)
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    refute_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 300
    assert Process.alive?(callback)
    :erlang.resume_process(guard)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 5_000
    refute Process.alive?(callback)
    flush()
  end

  test "B17 the guard as a child: a normal call leaves no child behind; a killed guard is a crash of that call only and takes no sibling or the supervisor down",
       ctx do
    test = self()
    c = blocking_config(ctx, test)
    {:ok, sup} = Task.Supervisor.start_link()
    sibling = Task.Supervisor.async_nolink(sup, fn -> Process.sleep(:infinity) end)

    {task, callback, guard} = run_under(sup, fn -> AiBatch.status(c, @job) end)
    assert guard in Task.Supervisor.children(sup)
    send(callback, :go)
    assert_receive {:ran, {:ok, %{state: :ending}}}, 5_000
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 5_000
    refute Process.alive?(guard)
    assert Task.Supervisor.children(sup) == [sibling.pid]

    {task, callback, guard} = run_under(sup, fn -> AiBatch.status(c, @job) end)
    callback_ref = Process.monitor(callback)
    Process.exit(guard, :kill)
    assert_receive {:ran, {:error, :provider_error}}, 5_000
    assert_receive {:DOWN, ^callback_ref, :process, ^callback, _}, 5_000
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 5_000
    assert Process.alive?(sup) and Process.alive?(sibling.pid)
    assert Task.Supervisor.children(sup) == [sibling.pid]
    flush()
  end

  test "B18 fallback: when the head of $ancestors is not a live Task.Supervisor that accepts the child, the guard is started with spawn_monitor and the read completes",
       ctx do
    test = self()
    c = config(ctx, fn op, arg -> answer(op, arg) end)

    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    {:ok, agent} = Agent.start_link(fn -> :ok end)
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)

    fake =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})

        receive do
          _ -> exit(:boom)
        end
      end)

    for ancestors <- [[dead], [agent], [dynamic], [fake], [:a_name], []] do
      spawn(fn ->
        Process.put(:"$ancestors", ancestors)
        send(test, {:fallback, AiBatch.status(c, @job)})
      end)

      assert_receive {:fallback, {:ok, %{state: :ending}}}, 5_000
    end

    # The full supervisor: the reader is its only child, so start_child is
    # refused ({:error, :max_children}) and the guard is started standalone.
    task = Task.Supervisor.async_nolink(full, fn -> AiBatch.status(c, @job) end)
    assert {:ok, {:ok, %{state: :ending}}} = Task.yield(task, 5_000)
    assert Process.alive?(full) and Process.alive?(dynamic) and Process.alive?(agent)
    assert DynamicSupervisor.which_children(dynamic) == []
    flush()
  end
end
