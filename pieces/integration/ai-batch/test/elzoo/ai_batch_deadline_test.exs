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

  defp options(ctx, respond) do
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
    ]
  end

  defp config(ctx, respond, bounds \\ Conformance.deadline_options()) do
    {:ok, c} = AiBatch.configure(options(ctx, respond) ++ bounds)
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
        direct_cancel(
          c,
          "trap-#{map_size(%{expected => 1})}-#{System.unique_integer([:positive])}"
        )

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

  # ---- call_supervisor -------------------------------------------------

  # The invariant tests use a total bound no case reaches.
  @held [receive_timeout_ms: 1_000, total_timeout_ms: 60_000]

  # A callback that reports {:entered, itself, its guard} (its only link) and
  # blocks until :go. With `trap` it traps exits, so only a kill ends it.
  defp held(ctx, test, extra, trap \\ false) do
    config(
      ctx,
      fn op, arg ->
        if trap, do: Process.flag(:trap_exit, true)
        {:links, [guard]} = Process.info(self(), :links)
        send(test, {:entered, self(), guard})

        receive do
          :go -> answer(op, arg)
        end
      end,
      @held ++ extra
    )
  end

  # Runs `fun` as a task of `sup`, as the EffectIntent owner runs a send.
  defp run_under(sup, fun) do
    test = self()
    task = Task.Supervisor.async_nolink(sup, fn -> send(test, {:ran, fun.()}) end)
    assert_receive {:entered, callback, guard}, 5_000
    {task.pid, callback, guard}
  end

  # Runs `fun` in a process outside any supervisor.
  defp run_outside(fun, ancestors \\ nil) do
    test = self()

    pid =
      spawn(fn ->
        if ancestors, do: Process.put(:"$ancestors", ancestors)
        send(test, {:ran, fun.()})
      end)

    assert_receive {:entered, callback, guard}, 5_000
    {pid, callback, guard}
  end

  defp down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
    reason
  end

  defp stop_async(sup, callback) do
    test = self()

    spawn(fn ->
      :ok = Supervisor.stop(sup)
      send(test, {:stopped, Process.alive?(callback)})
    end)
  end

  # A guard started under `sup` is its child; a plain guard is linked to its
  # callback's process only.
  defp supervised?(guard, sup), do: guard in Task.Supervisor.children(sup)
  defp plain?(guard, callback), do: Process.info(guard, :links) == {:links, [callback]}

  defp release(callback) do
    send(callback, :go)
    assert_receive {:ran, {:ok, %{state: :ending}}}, 5_000
  end

  test "B15 call_supervisor: nil, :owner, a pid and the name forms are accepted and kept; other values are refused; the default is nil",
       ctx do
    respond = fn op, arg -> answer(op, arg) end
    assert config(ctx, respond).call_supervisor == nil

    for v <- [
          nil,
          :owner,
          self(),
          :some_name,
          {:global, :x},
          {:via, Registry, {:reg, :x}},
          {:x, node()}
        ] do
      assert config(ctx, respond, call_supervisor: v).call_supervisor == v
    end

    for v <- ["sup", {"x", :nonode@nohost}, {:via, "Registry", :x}, 1, true, false, []] do
      assert AiBatch.configure(options(ctx, respond) ++ [call_supervisor: v]) ==
               {:error, :configuration},
             inspect(v)
    end
  end

  test "B16 default: the guard takes no slot of the Task.Supervisor that runs the reader",
       ctx do
    test = self()
    c = held(ctx, test, [])
    {:ok, sup} = Task.Supervisor.start_link(max_children: 2)
    {_task, callback, guard} = run_under(sup, fn -> AiBatch.status(c, @job) end)
    refute supervised?(guard, sup)
    assert plain?(guard, callback)
    assert {:ok, _} = Task.Supervisor.start_child(sup, fn -> :ok end)
    release(callback)
    flush()
  end

  test "B17 invariant, write: Supervisor.stop of the Task.Supervisor that runs a cancel send with call_supervisor: :owner returns only after the trapping callback has ended",
       ctx do
    test = self()
    c = held(ctx, test, [call_supervisor: :owner], true)
    req = direct_cancel(c, "b17")
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)

    {task, callback, guard} =
      run_under(sup, fn -> Elzoo.AiBatch.CancelAdapter.send_effect(req) end)

    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    guard_ref = Process.monitor(guard)
    stop_async(sup, callback)
    _ = down(task)
    refute_receive {:stopped, _}, 300
    assert Process.alive?(callback)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000
    # The send task's :DOWN may reach the guard before the supervisor's
    # :EXIT; either way the guard ends only after the callback (B18 is the
    # case where only the :EXIT can end it).
    assert_receive {:DOWN, ^guard_ref, :process, ^guard, _}, 5_000
    assert calls(:cancel) == 1
    flush()
  end

  test "B18 invariant, read: a status read outside the Task.Supervisor with call_supervisor: sup; Supervisor.stop of sup, or its parent killed, ends only after the trapping callback has ended; the reader gets provider_error",
       ctx do
    test = self()

    # Supervisor.stop: the guard ends with :shutdown once the callback is dead.
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    c = held(ctx, test, [call_supervisor: sup], true)
    {reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    guard_ref = Process.monitor(guard)
    stop_async(sup, callback)
    refute_receive {:stopped, _}, 300
    assert Process.alive?(callback) and Process.alive?(reader)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000
    assert_receive {:DOWN, ^guard_ref, :process, ^guard, :shutdown}, 5_000
    assert_receive {:ran, {:error, :provider_error}}, 5_000
    assert calls(:status) == 1

    # The supervisor's parent killed.
    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link()
        send(test, {:sup, sup})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:sup, sup}, 5_000
    c = held(ctx, test, [call_supervisor: sup], true)
    {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    refute_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 300
    assert Process.alive?(callback)
    :erlang.resume_process(guard)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 5_000
    refute Process.alive?(callback)
    assert_receive {:ran, {:error, :provider_error}}, 5_000
    assert calls(:status) == 1
    flush()
  end

  test "B19 guard shutdown: under a Task.Supervisor started with the deprecated shutdown: :brutal_kill, the stop still waits for the trapping callback",
       ctx do
    test = self()

    {{:ok, sup}, _} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Task.Supervisor.start_link(shutdown: :brutal_kill)
      end)

    Process.unlink(sup)
    c = held(ctx, test, [call_supervisor: sup], true)
    {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    stop_async(sup, callback)
    refute_receive {:stopped, _}, 300
    assert Process.alive?(callback)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000
    assert_receive {:ran, {:error, :provider_error}}, 5_000
    flush()
  end

  test "B20 the guard as a child: a normal call leaves no child behind; a killed guard is a crash of that call only and takes no sibling or the supervisor down",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    c = held(ctx, test, call_supervisor: sup)
    {:ok, sibling} = Task.Supervisor.start_child(sup, fn -> Process.sleep(:infinity) end)

    {reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(guard, sup)
    release(callback)
    _ = down(reader)
    _ = down(guard)
    assert Task.Supervisor.children(sup) == [sibling]

    {reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    Process.exit(guard, :kill)
    assert_receive {:ran, {:error, :provider_error}}, 5_000
    _ = down(callback)
    _ = down(reader)
    assert Task.Supervisor.children(sup) == [sibling]
    assert Process.alive?(sup) and Process.alive?(sibling)
    flush()
  end

  test "B21 fallback: a value that does not name a live Task.Supervisor that accepts the child starts the guard with spawn_monitor; the read completes; nothing else is called",
       ctx do
    test = self()
    dead = spawn(fn -> :ok end)
    _ = down(dead)
    {:ok, agent} = Agent.start(fn -> :ok end)
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    claims =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :claims_ready)

        receive do
          _ -> exit(:boom)
        end
      end)

    assert_receive :claims_ready, 5_000

    # :owner, by the head of the reader's $ancestors.
    owner = held(ctx, test, call_supervisor: :owner)

    for ancestors <- [[dead], [agent], [dynamic], [claims], [:a_name], []] do
      {_reader, callback, guard} = run_outside(fn -> AiBatch.status(owner, @job) end, ancestors)
      assert plain?(guard, callback), inspect(ancestors)
      release(callback)
    end

    # A Task.Supervisor at max_children: the reader is its only child.
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)
    {_task, callback, guard} = run_under(full, fn -> AiBatch.status(owner, @job) end)
    assert plain?(guard, callback)
    release(callback)

    # The value given directly.
    for v <- [dead, agent, dynamic, :b21_unregistered] do
      c = held(ctx, test, call_supervisor: v)
      {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
      assert plain?(guard, callback), inspect(v)
      release(callback)
    end

    assert Process.alive?(agent) and Process.alive?(dynamic) and Process.alive?(full)
    assert DynamicSupervisor.which_children(dynamic) == []
    assert calls(:status) == 11
    flush()
  end

  defmodule RaisingVia do
    def whereis_name(_), do: raise("lookup")
  end

  defmodule FlipVia do
    # The first lookup gives the Task.Supervisor, every later one the Agent.
    def whereis_name({counter, sup, agent}) do
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)
      if n == 0, do: sup, else: agent
    end
  end

  test "B22 name forms: an atom, {:global, n}, {:via, mod, n} and {name, node()} naming a Task.Supervisor make the guard its child; naming an Agent or nothing starts it with spawn_monitor",
       ctx do
    test = self()
    reg = :"b22_reg_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: reg})

    forms = fn tag ->
      atom = :"b22_#{tag}_#{System.unique_integer([:positive])}"
      g = {:global, atom}
      via = {:via, Registry, {reg, atom}}
      {[atom, g, via, {atom, node()}], [name: atom], [name: g], [name: via]}
    end

    {[atom, g, via, local], a, b, d} = forms.(:sup)

    sups =
      for opts <- [a, b, d] do
        {:ok, pid} = Task.Supervisor.start_link(opts)
        pid
      end

    for {name, sup} <- Enum.zip([atom, g, via, local], sups ++ [hd(sups)]) do
      c = held(ctx, test, call_supervisor: name)
      {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
      assert supervised?(guard, sup), inspect(name)
      release(callback)
    end

    {[atom, g, via, local], a, b, d} = forms.(:agent)

    agents =
      for opts <- [a, b, d] do
        {:ok, pid} = Agent.start(fn -> :ok end, opts)
        pid
      end

    {nothing, _, _, _} = forms.(:none)

    for name <- [atom, g, via, local] ++ nothing ++ [{:via, RaisingVia, :x}] do
      c = held(ctx, test, call_supervisor: name)
      {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
      assert plain?(guard, callback), inspect(name)
      release(callback)
    end

    assert Enum.all?(agents, &Process.alive?/1)
    flush()
  end

  test "B23 check, then call: start_child goes to the pid resolved and checked, never to the name again",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    {:ok, agent} = Agent.start(fn -> :ok end)
    counter = :counters.new(1, [])
    c = held(ctx, test, call_supervisor: {:via, FlipVia, {counter, sup, agent}})
    {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(guard, sup)
    assert :counters.get(counter, 1) == 1
    release(callback)
    assert Process.alive?(agent)
    assert Process.info(agent, :message_queue_len) == {:message_queue_len, 0}
    flush()
  end

  # Claims to be a Task.Supervisor, starts the child as a Task.Supervisor
  # would, lets it settle, then is killed before it replies: the start's
  # outcome is unknown to the caller.
  defp dying_supervisor(test) do
    fake =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :fake_ready)

        receive do
          {:"$gen_call", _from, {:start_task, args, _, _}} ->
            {:ok, child} = apply(Task.Supervised, :start_link, args)
            settle(child)
            send(test, {:first_guard, child})
            Process.exit(self(), :kill)
        end
      end)

    assert_receive :fake_ready, 5_000
    fake
  end

  defp settle(pid) do
    {:links, links} = Process.info(pid, :links) || {:links, []}

    if Enum.all?([pid | links -- [self()]], &settled?/1),
      do: :ok,
      else: settle_again(pid)
  end

  defp settle_again(pid) do
    :erlang.yield()
    settle(pid)
  end

  defp settled?(pid), do: Process.info(pid, :status) in [nil, {:status, :waiting}]

  test "B24 single start: a start whose outcome is unknown never runs the callback; the fallback guard makes the only call",
       ctx do
    test = self()
    fake = dying_supervisor(test)
    c = config(ctx, fn op, arg -> answer(op, arg) end, @held ++ [call_supervisor: fake])
    assert {{:ok, %{state: :ending}}, _} = read(:status, c)
    assert_receive {:first_guard, first}, 5_000
    assert down(first) in [:shutdown, :noproc]
    refute Process.alive?(fake)
    flush()
  end

  # In the caller: each operation in turn; after each, the caller's messages
  # and monitors. During each call the callback reports whether its guard is
  # linked to the caller and what the caller monitors.
  defp probe(c, ctx, test) do
    {:ok, a} =
      AiBatch.admit_submit(
        c,
        Conformance.submit_declaration(
          Conformance.submission(@model),
          "b25-#{inspect(self())}",
          10_000
        )
      )

    :ok = Staging.put(ctx.staging, a)

    submit = %{
      context: c,
      key: a.key,
      attempt_id: "att-1",
      arguments: a.arguments,
      binding: Elzoo.AiBatch.TestSubmitBinding.__effect_intent_binding__().digest
    }

    cancel = direct_cancel(c, "b25-#{inspect(self())}")

    for {op, run} <- [
          submit: fn -> Elzoo.AiBatch.SubmitAdapter.send_effect(submit) end,
          cancel: fn -> Elzoo.AiBatch.CancelAdapter.send_effect(cancel) end,
          status: fn -> AiBatch.status(c, @job) end,
          results: fn -> AiBatch.results(c, @job, 0, join(c)) end
        ] do
      result = run.()

      send(
        test,
        {:after, op, result, Process.info(self(), :messages), Process.info(self(), :monitors)}
      )
    end
  end

  defp observe(test) do
    fn op, arg ->
      [caller | _] = Process.get(:"$callers")
      {:links, [guard]} = Process.info(self(), :links)
      {:links, caller_links} = Process.info(caller, :links)
      {:monitors, monitors} = Process.info(caller, :monitors)
      # ELZ-553: the caller monitors the guard and, once it has verified and
      # authorized it, the callback's process.
      monitored? = Enum.sort(monitors) == Enum.sort([{:process, guard}, {:process, self()}])
      send(test, {:during, op, guard in caller_links, monitored?})
      answer(op, arg)
    end
  end

  defp assert_clean(path) do
    for op <- [:submit, :cancel, :status, :results] do
      assert_receive {:during, ^op, linked?, monitored?}, 5_000
      refute linked?, inspect({path, op})
      assert monitored?, inspect({path, op})
      assert_receive {:after, ^op, _result, messages, monitors}, 5_000
      assert messages == {:messages, []}, inspect({path, op, messages})
      assert monitors == {:monitors, []}, inspect({path, op, monitors})
      assert calls(op) == 1
    end
  end

  test "B25 caller invariants on both paths: no message or monitor of the call after each operation; the guard is not linked to the caller",
       ctx do
    test = self()

    # Supervised: the caller outside the named Task.Supervisor.
    {:ok, sup} = Task.Supervisor.start_link()
    c = config(ctx, observe(test), @held ++ [call_supervisor: sup])
    spawn(fn -> probe(c, ctx, test) end)
    assert_clean(:supervised)

    # Fallback: a Task.Supervisor at max_children, the caller its only child.
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)
    c = config(ctx, observe(test), @held ++ [call_supervisor: :owner])
    Task.Supervisor.start_child(full, fn -> probe(c, ctx, test) end)
    assert_clean(:fallback)

    # The default.
    c = config(ctx, observe(test), @held)
    spawn(fn -> probe(c, ctx, test) end)
    assert_clean(:default)
    flush()
  end

  test "B26 an exit signal (:normal or :boom) from a process other than the guard's supervisor does not end the call, with and without the option",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for extra <- [[], [call_supervisor: sup]], reason <- [:normal, :boom] do
      c = held(ctx, test, extra)
      {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
      :erlang.suspend_process(guard)

      sender =
        spawn(fn ->
          Process.exit(guard, reason)
          send(callback, :go)
        end)

      _ = down(sender)
      _ = down(callback)
      :erlang.resume_process(guard)
      assert_receive {:ran, {:ok, %{state: :ending}}}, 5_000, inspect({extra, reason})
    end

    assert calls(:status) == 4
    flush()
  end

  # A pid of another node, made without distribution (NEW_PID_EXT).
  defp remote_pid do
    node = "elzoo_remote@nohost"
    :erlang.binary_to_term(<<131, 88, 119, byte_size(node), node::binary, 1::32, 0::32, 1::32>>)
  end

  test "B27 :owner with the head of $ancestors on another node takes the fallback without calling it; a remote pid given directly is called as given",
       ctx do
    test = self()
    remote = remote_pid()
    refute node(remote) == node()
    :erlang.trace_pattern({Task.Supervisor, :start_child, 3}, true, [:local])

    try do
      for {value, ancestors, called?} <- [{:owner, [remote], false}, {remote, nil, true}] do
        c = config(ctx, fn op, arg -> answer(op, arg) end, @held ++ [call_supervisor: value])

        reader =
          spawn(fn ->
            if ancestors, do: Process.put(:"$ancestors", ancestors)

            receive do
              :go -> send(test, {:ran, AiBatch.status(c, @job)})
            end
          end)

        :erlang.trace(reader, true, [:call])
        send(reader, :go)
        assert_receive {:ran, {:ok, %{state: :ending}}}, 5_000

        called =
          receive do
            {:trace, ^reader, :call, {Task.Supervisor, :start_child, [^remote | _]}} -> true
          after
            100 -> false
          end

        assert called == called?, inspect(value)
      end
    after
      :erlang.trace_pattern({Task.Supervisor, :start_child, 3}, false, [:local])
    end

    assert calls(:status) == 2
    flush()
  end

  test "B28 no credential in the logs on the paths that can log: each overrun, a refused supervisor start, a killed supervised guard, a provider failure carrying the credential",
       ctx do
    test = self()

    log =
      capture_log([level: :debug], fn ->
        # Each of the four operations overruns.
        c = config(ctx, stall(test))

        assert {{:outcome, _, {:unknown, :timeout, _}}, _} = write(:submit, c, ctx, "b28-s")
        assert {{:outcome, _, {:unknown, :timeout}}, _} = write(:cancel, c, ctx, "b28-c")

        assert {{:error, :timeout}, _} = read(:status, c)
        assert {{:error, :timeout}, _} = read(:results, c)

        # A Task.Supervisor at max_children refuses the guard: the fallback.
        {:ok, full} = Task.Supervisor.start_link(max_children: 1)
        r = config(ctx, fn op, arg -> answer(op, arg) end, @held ++ [call_supervisor: :owner])
        task = Task.Supervisor.async_nolink(full, fn -> AiBatch.status(r, @job) end)
        assert {:ok, {:ok, %{state: :ending}}} = Task.yield(task, 5_000)

        # A supervised guard killed mid-call.
        {:ok, sup} = Task.Supervisor.start_link()
        k = held(ctx, test, call_supervisor: sup)
        {_reader, _callback, guard} = run_outside(fn -> AiBatch.status(k, @job) end)
        Process.exit(guard, :kill)
        assert_receive {:ran, {:error, :provider_error}}, 5_000

        # A provider failure whose meta carries the credential (the two reads
        # above each called the provider once).
        assert calls(:status) == 2
        f = config(ctx, fn _, _ -> {:failure, :provider_error, %{body: @secret}} end)
        assert {{:error, :provider_error}, _} = read(:status, f)
      end)

    refute log =~ @secret
    flush()
  end

  test "B29 after the stop: a result or a crash report already in the mailbox is taken; nothing is an overrun; a message of another call is left alone" do
    ref = make_ref()
    other = make_ref()

    send(self(), {ref, {:returned, {:ok, :ending}}})
    assert AiBatch.after_stop(ref) == {:returned, {:ok, :ending}}

    send(self(), {ref, :crashed})
    assert AiBatch.after_stop(ref) == :crashed

    assert AiBatch.after_stop(ref) == :overrun

    send(self(), {other, {:returned, :late}})
    assert AiBatch.after_stop(ref) == :overrun
    assert_received {^other, {:returned, :late}}
  end

  # Claims to be a Task.Supervisor and answers {:start_task, ...} with
  # `reply.(caller)`, starting nothing.
  defp lying_supervisor(test, reply) do
    pid =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :liar_ready)

        receive do
          {:"$gen_call", {caller, _} = from, {:start_task, _, _, _}} ->
            GenServer.reply(from, reply.(caller))
        end
      end)

    assert_receive :liar_ready, 5_000
    pid
  end

  test "B30 a start_child reply that is not {:ok, pid} of another process starts the guard with spawn_monitor and the read completes",
       ctx do
    test = self()

    for reply <- [
          fn _ -> {:ok, :undefined} end,
          fn _ -> {:ok, nil} end,
          fn caller -> {:ok, caller} end
        ] do
      liar = lying_supervisor(test, reply)
      c = held(ctx, test, call_supervisor: liar)
      {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
      assert plain?(guard, callback)
      release(callback)
    end

    assert calls(:status) == 3
    flush()
  end

  # ELZ-553 (#1340): the start commits only to a guard that identified itself,
  # the guard watches its callback through a monitor, a result behind the stop
  # is kept, and every wait of the caller after the deadline or a result is
  # bounded. Each test waits with its own bound, so a control that restores a
  # wait without bound fails at that bound instead of hanging the suite.

  @b [receive_timeout_ms: 1_000, total_timeout_ms: 1_000]

  # Runs `fun` in a process linked to the test. It reports
  # {:ran, pid, result, elapsed ms, its messages, its monitors} at once; with
  # `hold` it then stays alive until :release and reports its mailbox again.
  defp reader(fun, hold \\ false) do
    test = self()

    spawn_link(fn ->
      started = System.monotonic_time(:millisecond)
      result = fun.()
      elapsed = System.monotonic_time(:millisecond) - started

      send(
        test,
        {:ran, self(), result, elapsed, Process.info(self(), :messages),
         Process.info(self(), :monitors)}
      )

      if hold do
        receive do
          :release ->
            send(
              test,
              {:held, self(), Process.info(self(), :messages), Process.info(self(), :monitors)}
            )
        end
      end
    end)
  end

  # A live process that keeps every message it receives.
  defp bystander, do: spawn_link(fn -> bystander_loop([]) end)

  defp bystander_loop(got) do
    receive do
      {:bystander_report, from} ->
        send(from, {:bystander, self(), Enum.reverse(got)})
        bystander_loop(got)

      msg ->
        bystander_loop([msg | got])
    end
  end

  defp bystander_got(pid) do
    send(pid, {:bystander_report, self()})
    assert_receive {:bystander, ^pid, got}, 5_000
    got
  end

  # Claims the Task.Supervisor $initial_call and answers one start_child with
  # `answer.(from, args)`, run in the stand-in; then stays alive.
  defp stand_in(answer) do
    test = self()

    pid =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :stand_in_ready)

        receive do
          {:"$gen_call", from, {:start_task, args, _, _}} -> answer.(from, args)
        end

        receive do
          :never -> :ok
        end
      end)

    assert_receive :stand_in_ready, 5_000
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # A hostile stand-in: it reads the attempt's alias from the guard function's
  # environment, identifies itself with it, replies {:ok, self()}, forwards
  # every message it receives to the test, and on the go runs
  # `after_go.(ref, caller)`. It starts no guard.
  defp forger(test, after_go) do
    stand_in(fn {caller, _} = from, args ->
      {:env, env} = :erlang.fun_info(find_fun(args), :env)
      ref = Enum.find(env, &is_reference/1)
      send(ref, {ref, :ready, self()})
      GenServer.reply(from, {:ok, self()})
      forward(test, ref, caller, after_go)
    end)
  end

  defp forward(test, ref, caller, after_go) do
    receive do
      msg ->
        send(test, {:forger_got, self(), msg})
        if msg == {ref, :go}, do: after_go.(ref, caller)
        forward(test, ref, caller, after_go)
    end
  end

  defp find_fun(f) when is_function(f), do: f
  defp find_fun(t) when is_tuple(t), do: find_fun(Tuple.to_list(t))
  defp find_fun(l) when is_list(l), do: Enum.find_value(l, &find_fun/1)
  defp find_fun(_), do: nil

  # A callback that unlinks itself from each of its links, then `next`.
  defp unlinker(test, next) do
    fn op, arg ->
      send(test, {:unlinker, self()})
      {:links, links} = Process.info(self(), :links)
      Enum.each(links, &Process.unlink/1)
      next.(op, arg)
    end
  end

  # A callback that reports {:entered, itself, its guard} and answers on :go.
  defp gated(ctx, test, bounds, trap \\ false) do
    config(
      ctx,
      fn op, arg ->
        if trap, do: Process.flag(:trap_exit, true)
        {:links, [guard]} = Process.info(self(), :links)
        send(test, {:entered, self(), guard})

        receive do
          :go -> answer(op, arg)
        end
      end,
      bounds
    )
  end

  # Polls `fun` (no sleep) until it is true or `ms` have passed.
  defp poll(fun, ms \\ 5_000), do: poll_until(fun, System.monotonic_time(:millisecond) + ms)

  defp poll_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        :erlang.yield()
        poll_until(fun, deadline)
    end
  end

  defp queued?(pid, pattern), do: Enum.any?(elem(Process.info(pid, :messages), 1), pattern)

  defp idle?(pid),
    do:
      Process.info(pid, [:status, :message_queue_len]) in [
        nil,
        [status: :waiting, message_queue_len: 0]
      ]

  defp status(c), do: fn -> AiBatch.status(c, @job) end

  test "B31 (ELZ-553 1) a start reply naming another live process: the fallback makes the only call, the other process gets nothing, the real guard is stopped at once",
       ctx do
    test = self()
    other = bystander()

    sup =
      stand_in(fn from, args ->
        {:ok, child} = apply(Task.Supervised, :start_link, args)
        send(test, {:real_guard, child})
        GenServer.reply(from, {:ok, other})
      end)

    c = config(ctx, &answer/2, @b ++ [call_supervisor: sup])
    r = reader(status(c), true)
    assert_receive {:real_guard, child}, 5_000
    child_ref = Process.monitor(child)
    assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 2_000
    assert result == {:ok, %{state: :ending}}
    assert elapsed < 2_000
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
    assert calls(:status) == 1
    # The reader is still alive: only the caller's stop ends the real guard
    # before its 5,000 ms go wait.
    assert_receive {:DOWN, ^child_ref, :process, ^child, :normal}, 1_000
    assert bystander_got(other) == []
    assert Process.alive?(other)
    send(r, :release)
    assert_receive {:held, ^r, {:messages, []}, {:monitors, []}}, 5_000
  end

  test "B32 (ELZ-553 2) a start reply naming a process that never identifies itself: the fallback after total_timeout_ms, one call",
       ctx do
    other = bystander()
    sup = stand_in(fn from, _args -> GenServer.reply(from, {:ok, other}) end)
    c = config(ctx, &answer/2, @b ++ [call_supervisor: sup])
    r = reader(status(c))
    assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 3_000
    assert result == {:ok, %{state: :ending}}
    assert elapsed >= 1_000 and elapsed < 3_000, inspect(elapsed)
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
    assert calls(:status) == 1
    assert bystander_got(other) == []
  end

  test "B33 (ELZ-553 3) a callback that unlinks itself and returns: the result within the bound, with and without call_supervisor; a cancel too",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for extra <- [[], [call_supervisor: sup]] do
      c = config(ctx, unlinker(test, &answer/2), @b ++ extra)
      r = reader(status(c))
      assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 2_000
      assert result == {:ok, %{state: :ending}}, inspect(extra)
      assert elapsed < 2_000
      assert_receive {:unlinker, cb}
      refute Process.alive?(cb)
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert calls(:status) == 1
    end

    _ = :sys.get_state(sup)
    assert Task.Supervisor.children(sup) == []

    for extra <- [[], [call_supervisor: :owner]] do
      c = config(ctx, unlinker(test, &answer/2), @b ++ extra)

      assert {{:outcome, _, {:cancelled, :ending}}, elapsed} =
               write(:cancel, c, ctx, "u#{length(extra)}")

      assert elapsed < 2_000
      assert_receive {:unlinker, _}
    end
  end

  test "B34 (ELZ-553 4) a callback that unlinks itself and then stalls: a timeout within the bound, and it is dead at the return",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    stalls =
      unlinker(test, fn _, _ ->
        receive do
          :never -> :ok
        end
      end)

    for extra <- [[], [call_supervisor: sup]] do
      c = config(ctx, stalls, @b ++ extra)
      r = reader(status(c))
      assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 2_000
      assert result == {:error, :timeout}
      assert elapsed < 2_000
      assert_receive {:unlinker, cb}
      refute Process.alive?(cb)
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert calls(:status) == 1
    end
  end

  test "B35 (ELZ-553 5) the identification of an abandoned attempt, sent after the caller moved on, leaves nothing in its mailbox",
       ctx do
    test = self()

    sup =
      stand_in(fn from, args ->
        GenServer.reply(from, {:error, :refused})
        {:ok, child} = apply(Task.Supervised, :start_link, args)
        settle(child)
        send(test, {:late_guard, child})
      end)

    c = config(ctx, &answer/2, @b ++ [call_supervisor: sup])
    r = reader(status(c), true)
    assert_receive {:ran, ^r, {:ok, %{state: :ending}}, _, _, _}, 2_000
    assert_receive {:late_guard, child}, 5_000
    child_ref = Process.monitor(child)
    send(r, :release)
    assert_receive {:held, ^r, {:messages, []}, {:monitors, []}}, 5_000
    assert calls(:status) == 1
    # It never ran the callback, and it ends with the reader.
    assert_receive {:DOWN, ^child_ref, :process, ^child, _}, 5_000
    assert calls(:status) == 0
  end

  test "B36 (ELZ-553 6) a result that the callback sent behind the stop is forwarded and taken, with and without call_supervisor; a cancel too",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    # Suspends the guard until the stop is queued, lets the callback answer
    # behind it, then resumes the guard.
    behind_the_stop = fn ->
      assert_receive {:entered, cb, guard}, 5_000
      :erlang.suspend_process(guard)
      assert poll(fn -> queued?(guard, &match?({_, :stop}, &1)) end)
      cb_ref = Process.monitor(cb)
      send(cb, :go)
      assert_receive {:DOWN, ^cb_ref, :process, ^cb, _}, 5_000
      :erlang.resume_process(guard)
    end

    for extra <- [[], [call_supervisor: sup]] do
      c = gated(ctx, test, @b ++ extra)
      r = reader(status(c))
      behind_the_stop.()
      assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 3_000
      assert result == {:ok, %{state: :ending}}, inspect(extra)
      assert elapsed < 3_000
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert calls(:status) == 1
    end

    c = gated(ctx, test, @b)
    {:ok, a} = AiBatch.admit_cancel(c, Conformance.cancel_declaration(@job, "b36", 10_000))
    key = a.key
    {:ok, :dispatched} = Intent.advance(owner(c.cancel_binding, c, a, ctx), :dispatch)
    behind_the_stop.()
    assert_receive {AiBatch, ^key, {:outcome, _, {:cancelled, :ending}}}, 5_000
    assert calls(:cancel) == 1
  end

  test "B37 (ELZ-553 7) an abandoned start leaves nothing: replies {:ok, nil}, {:ok, :undefined}, {:ok, caller} after the real guard identified itself, and a supervisor that dies before it replies",
       ctx do
    for reply <- [
          fn _ -> {:ok, nil} end,
          fn _ -> {:ok, :undefined} end,
          fn caller -> {:ok, caller} end
        ] do
      sup =
        stand_in(fn {caller, _} = from, args ->
          {:ok, child} = apply(Task.Supervised, :start_link, args)
          settle(child)
          GenServer.reply(from, reply.(caller))
        end)

      c = config(ctx, &answer/2, @b ++ [call_supervisor: sup])
      r = reader(status(c))
      assert_receive {:ran, ^r, result, _, msgs, mons}, 2_000
      assert result == {:ok, %{state: :ending}}
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert calls(:status) == 1
    end

    fake = dying_supervisor(self())
    c = config(ctx, &answer/2, @b ++ [call_supervisor: fake])
    r = reader(status(c))
    assert_receive {:ran, ^r, result, _, msgs, mons}, 2_000
    assert result == {:ok, %{state: :ending}}
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
    assert calls(:status) == 1
    assert_receive {:first_guard, _}, 5_000
  end

  test "B38 (ELZ-553 8) a forged identification: the waits stay bounded, the forger is killed, no callback runs, nothing is left",
       ctx do
    test = self()

    # a: the forger never answers after the go.
    f = forger(test, fn _, _ -> :ok end)
    f_ref = Process.monitor(f)
    c = config(ctx, &answer/2, @b ++ [call_supervisor: f])
    r = reader(status(c), true)
    assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 8_500
    assert result == {:error, :timeout}
    assert elapsed >= 6_000 and elapsed < 8_000, inspect(elapsed)
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
    assert_receive {:DOWN, ^f_ref, :process, ^f, :killed}, 1_000
    assert_received {:forger_got, ^f, {ref, :go}}
    assert_received {:forger_got, ^f, {^ref, :stop}}
    refute_received {:forger_got, _, _}
    assert calls(:status) == 0
    # The alias is gone: a late message to it is not delivered.
    send(ref, {ref, :late})
    send(r, :release)
    assert_receive {:held, ^r, {:messages, []}, {:monitors, []}}, 5_000

    # b: the forger answers the go with a forged result and never ends.
    f = forger(test, fn ref, _ -> send(ref, {ref, {:returned, {:ok, :ending}}}) end)
    f_ref = Process.monitor(f)
    c = config(ctx, &answer/2, @b ++ [call_supervisor: f])
    r = reader(status(c))
    assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 7_500
    assert result == {:ok, %{state: :ending}}
    assert elapsed >= 5_000 and elapsed < 7_000, inspect(elapsed)
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
    assert_receive {:DOWN, ^f_ref, :process, ^f, :killed}, 1_000
    assert_received {:forger_got, ^f, {_, :go}}
    refute_received {:forger_got, _, _}
    assert calls(:status) == 0
  end

  test "B39 (ELZ-553 9) a real guard suspended for good: on the expired stop wait the caller kills the callback and the guard; both are dead at the return",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for extra <- [[], [call_supervisor: sup]] do
      c = gated(ctx, test, @b ++ extra)
      r = reader(status(c))
      assert_receive {:entered, cb, guard}, 5_000
      on_exit(fn -> Process.exit(guard, :kill) end)
      g_ref = Process.monitor(guard)
      :erlang.suspend_process(guard)
      assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 8_500
      refute Process.alive?(cb)
      refute Process.alive?(guard)
      assert result == {:error, :timeout}
      assert elapsed >= 6_000 and elapsed < 8_000, inspect(elapsed)
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert_receive {:DOWN, ^g_ref, :process, ^guard, :killed}, 1_000
      assert calls(:status) == 1
    end

    _ = :sys.get_state(sup)
    assert Task.Supervisor.children(sup) == []
  end

  test "B40 (ELZ-553) kill order: on the expired stop wait the callback is gone before the guard is killed, so an orderly stop of the named supervisor cannot finish while the provider lives",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    c = gated(ctx, test, @b ++ [call_supervisor: sup], true)
    r = reader(status(c))
    assert_receive {:entered, cb, guard}, 5_000
    on_exit(fn -> Process.exit(guard, :kill) end)
    cb_ref = Process.monitor(cb)
    g_ref = Process.monitor(guard)
    :erlang.suspend_process(guard)
    stop_async(sup, cb)
    assert_receive {:ran, ^r, {:error, :timeout}, _, _, _}, 8_500
    assert_receive {:stopped, false}, 5_000
    assert_receive {:DOWN, first, :process, _, _}, 1_000
    assert first == cb_ref
    assert_receive {:DOWN, ^g_ref, :process, ^guard, :killed}, 1_000
  end

  test "B41 (ELZ-553) a guard killed by another process: the caller kills the callback that traps exits or unlinked itself; a crash, nothing left",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for extra <- [[], [call_supervisor: sup]] do
      c = gated(ctx, test, [receive_timeout_ms: 1_000, total_timeout_ms: 10_000] ++ extra, true)
      r = reader(status(c))
      assert_receive {:entered, cb, guard}, 5_000
      Process.exit(guard, :kill)
      assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 2_000
      refute Process.alive?(cb)
      assert result == {:error, :provider_error}
      assert elapsed < 2_000
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert calls(:status) == 1
    end
  end

  test "B42 (ELZ-553) the callback runs only on the caller's own authorization: while the caller is held after the go, the reported callback waits; once the caller runs, it verifies, monitors and starts it",
       ctx do
    test = self()

    sup =
      stand_in(fn from, args ->
        {:ok, child} = apply(Task.Supervised, :start_link, args)
        settle(child)
        send(test, {:held_guard, child, self()})

        receive do
          :reply_now -> GenServer.reply(from, {:ok, child})
        end
      end)

    c =
      config(
        ctx,
        fn op, arg ->
          [caller | _] = Process.get(:"$callers")
          {:monitored_by, by} = Process.info(self(), :monitored_by)
          send(test, {:started, caller in by})
          answer(op, arg)
        end,
        receive_timeout_ms: 1_000,
        total_timeout_ms: 10_000,
        call_supervisor: sup
      )

    r = reader(status(c))
    assert_receive {:held_guard, guard, si}, 5_000
    # The go reaches a suspended guard; the caller then waits for the report.
    :erlang.suspend_process(guard)
    send(si, :reply_now)
    assert poll(fn -> queued?(guard, &match?({_, :go}, &1)) end)
    assert poll(fn -> idle?(r) end)
    :erlang.suspend_process(r)
    :erlang.resume_process(guard)
    # The guard spawns the callback's process and reports it to the held
    # caller; nothing else may start the provider.
    assert poll(fn -> match?({:links, [_, _]}, Process.info(guard, :links)) and idle?(guard) end)
    {:links, links} = Process.info(guard, :links)
    [call] = links -- [si]
    assert poll(fn -> idle?(call) end)
    refute_received {:started, _}
    assert calls(:status) == 0
    :erlang.resume_process(r)
    assert_receive {:started, true}, 5_000
    assert_receive {:ran, ^r, {:ok, %{state: :ending}}, _, {:messages, []}, {:monitors, []}}, 5_000
    assert calls(:status) == 1
  end

  test "B43 (ELZ-553) a forged callback report naming the caller itself or an unrelated process is a crash; the named process is never signalled",
       ctx do
    test = self()

    for named <- [:caller, :bystander] do
      other = bystander()

      f =
        forger(test, fn ref, caller ->
          send(ref, {ref, :call, if(named == :caller, do: caller, else: other)})
        end)

      c = config(ctx, &answer/2, @b ++ [call_supervisor: f])
      r = reader(status(c), true)
      assert_receive {:ran, ^r, result, elapsed, msgs, mons}, 2_000
      assert result == {:error, :provider_error}, inspect(named)
      assert elapsed < 2_000
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert Process.alive?(r)
      assert bystander_got(other) == []
      assert Process.alive?(other)
      assert_received {:forger_got, ^f, {ref, :go}}
      assert_received {:forger_got, ^f, {^ref, :stop}}
      refute_received {:forger_got, _, _}
      assert calls(:status) == 0
      send(r, :release)
      assert_receive {:held, ^r, {:messages, []}, {:monitors, []}}, 5_000
    end
  end
end
