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

  # The callback's guard: under `runtime/bounded-call` the callback's process
  # is linked to its guard and, in the supervised form, to its supervisor; the
  # guard is the link that is not a Task.Supervisor.
  defp guard_of(callback) do
    {:links, links} = Process.info(callback, :links)
    [guard] = Enum.reject(links, &task_supervisor?/1)
    guard
  end

  defp task_supervisor?(pid) do
    :erlang.process_info(pid, {:dictionary, :"$initial_call"}) ==
      {{:dictionary, :"$initial_call"}, {:supervisor, Task.Supervisor, 1}}
  catch
    _, _ -> false
  end

  # A callback that reports {:entered, itself, its guard} and blocks until
  # :go. With `trap` it traps exits, so only a kill ends it.
  defp held(ctx, test, extra, trap \\ false) do
    config(
      ctx,
      fn op, arg ->
        if trap, do: Process.flag(:trap_exit, true)
        send(test, {:entered, self(), guard_of(self())})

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

  # Under `runtime/bounded-call` the callback's process (the work), not the
  # guard, is the child of `sup`; in the plain form the callback is linked to
  # its guard only.
  defp supervised?(callback, sup), do: callback in Task.Supervisor.children(sup)
  defp plain?(guard, callback), do: Process.info(callback, :links) == {:links, [guard]}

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
    refute supervised?(callback, sup)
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

    assert supervised?(callback, sup)
    # The callback is the child: the stop returns with it dead, even while
    # its guard is suspended (ELZ-507 P9).
    :erlang.suspend_process(guard)
    guard_ref = Process.monitor(guard)
    stop_async(sup, callback)
    assert_receive {:stopped, false}, 5_000
    _ = down(task)
    :erlang.resume_process(guard)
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
    assert supervised?(callback, sup)
    :erlang.suspend_process(guard)
    guard_ref = Process.monitor(guard)
    stop_async(sup, callback)
    assert_receive {:stopped, false}, 5_000
    assert Process.alive?(reader)
    :erlang.resume_process(guard)
    assert_receive {:DOWN, ^guard_ref, :process, ^guard, _}, 5_000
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
    assert supervised?(callback, sup)
    :erlang.suspend_process(guard)
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 5_000
    refute Process.alive?(callback)
    :erlang.resume_process(guard)
    assert_receive {:ran, {:error, :provider_error}}, 5_000
    assert calls(:status) == 1
    flush()
  end

  test "B19 guard shutdown: under a Task.Supervisor started with the deprecated shutdown: :brutal_kill, the stop returns with the trapping callback dead",
       ctx do
    test = self()

    {{:ok, sup}, _} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Task.Supervisor.start_link(shutdown: :brutal_kill)
      end)

    Process.unlink(sup)
    c = held(ctx, test, [call_supervisor: sup], true)
    {_reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(callback, sup)
    :erlang.suspend_process(guard)
    stop_async(sup, callback)
    assert_receive {:stopped, false}, 5_000
    :erlang.resume_process(guard)
    assert_receive {:ran, {:error, :provider_error}}, 5_000
    flush()
  end

  test "B20 the callback as a child: a normal call leaves no child behind; a killed guard is a crash of that call only and takes no sibling or the supervisor down",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    c = held(ctx, test, call_supervisor: sup)
    {:ok, sibling} = Task.Supervisor.start_child(sup, fn -> Process.sleep(:infinity) end)

    {reader, callback, guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(callback, sup)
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
      {_reader, callback, _guard} = run_outside(fn -> AiBatch.status(c, @job) end)
      assert supervised?(callback, sup), inspect(name)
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
    {_reader, callback, _guard} = run_outside(fn -> AiBatch.status(c, @job) end)
    assert supervised?(callback, sup)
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
      guard = guard_of(self())
      {:links, caller_links} = Process.info(caller, :links)
      {:monitors, monitors} = Process.info(caller, :monitors)
      send(test, {:during, op, guard in caller_links, monitors == [{:process, guard}]})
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

        :erlang.trace(reader, true, [:call, :set_on_spawn])
        send(reader, :go)
        assert_receive {:ran, {:ok, %{state: :ending}}}, 5_000

        called =
          receive do
            {:trace, _, :call, {Task.Supervisor, :start_child, [^remote | _]}} -> true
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

  ## ELZ-513: the store fetch and the cases of the shared guard

  defmodule RaisingStore do
    @behaviour Elzoo.AiBatch.SubmissionStore
    @impl true
    def fetch(_server, _key, _digests), do: raise("store")
  end

  defmodule ExitingStore do
    @behaviour Elzoo.AiBatch.SubmissionStore
    @impl true
    def fetch(_server, _key, _digests), do: exit(:store)
  end

  defmodule KillingStore do
    @behaviour Elzoo.AiBatch.SubmissionStore
    @impl true
    def fetch(_server, _key, _digests), do: Process.exit(self(), :kill)
  end

  # A Config with `submissions` and a credential Need that reports each read.
  defp store_config(ctx, submissions, bounds) do
    test = self()

    opts =
      Keyword.merge(options(ctx, fn op, arg -> answer(op, arg) end),
        submissions: submissions,
        credentials: fn ->
          send(test, :credential_read)
          {:ok, @secret}
        end
      )

    {:ok, c} = AiBatch.configure(opts ++ Conformance.deadline_options() ++ bounds)
    c
  end

  # A submit request for the send, its body staged in the test's Staging only
  # when `stage?`.
  defp submit_request(c, ctx, ref, stage?) do
    {:ok, a} =
      AiBatch.admit_submit(
        c,
        Conformance.submit_declaration(Conformance.submission(@model), ref, 10_000)
      )

    if stage?, do: :ok = Staging.put(ctx.staging, a)

    %{
      context: c,
      key: a.key,
      attempt_id: "att-1",
      arguments: a.arguments,
      binding: Elzoo.AiBatch.TestSubmitBinding.__effect_intent_binding__().digest
    }
  end

  # The send of `r` in a process of its own (trapping exits when `trap`):
  # its result, its whole mailbox 100 ms after the return, and its trap-exit
  # flag; it then waits for :done.
  defp send_in_process(r, trap) do
    test = self()

    spawn(fn ->
      if trap, do: Process.flag(:trap_exit, true)
      result = Elzoo.AiBatch.SubmitAdapter.send_effect(r)
      Process.sleep(100)

      send(
        test,
        {:sent, self(), result, Process.info(self(), :messages), Process.info(self(), :trap_exit)}
      )

      receive do
        :done -> :ok
      end
    end)
  end

  @items length(Conformance.submission("m")["items"])
  @missing {:unknown, :provider_error, %{orphans: []}}

  test "B31 submit_store_fetch_leaves_no_message: answered, raising, exiting and silent store fetches leave a trapping caller an empty mailbox; the exact delivered outcomes",
       ctx do
    for {store, bounds, expected} <- [
          {{Staging, ctx.staging}, [], :answer},
          {{RaisingStore, self()}, [], :missing},
          {{ExitingStore, self()}, [], :missing},
          {{Elzoo.AiBatch.SilentStore, self()}, [store_timeout_ms: 50], :missing}
        ] do
      c = store_config(ctx, store, bounds)
      r = submit_request(c, ctx, "b31-#{inspect(store)}", true)
      key = r.key
      pid = send_in_process(r, true)
      assert_receive {:sent, ^pid, result, messages, trap}, 5_000
      send(pid, :done)
      assert messages == {:messages, []}, inspect({store, messages})
      assert trap == {:trap_exit, true}
      assert_receive {AiBatch, ^key, {:outcome, "att-1", outcome}}, 1_000

      case expected do
        :answer ->
          assert is_map(result), inspect(result)

          assert {:submitted,
                  %{job_ref: %{provider_job_id: "job-1"}, item_count: @items, orphans: []}} =
                   outcome

          assert calls(:submit) == 1
          assert_received :credential_read

        :missing ->
          assert result == {:error, :adapter_error, :ai_batch}, inspect({store, result})
          assert outcome == @missing, inspect({store, outcome})
          assert calls(:submit) == 0
          refute_received :credential_read
      end

      flush()
    end
  end

  test "B32 submit_store_fetch_killed: a store fetch killed in its process is the missing-body result; the non-trapping caller lives",
       ctx do
    # The existing S8 result for a body that was never staged.
    c = store_config(ctx, {Staging, ctx.staging}, [])
    r = submit_request(c, ctx, "b32-missing", false)
    key = r.key
    pid = send_in_process(r, false)
    assert_receive {:sent, ^pid, missing, {:messages, []}, _}, 5_000
    send(pid, :done)
    assert_receive {AiBatch, ^key, {:outcome, "att-1", @missing}}, 1_000

    c = store_config(ctx, {KillingStore, self()}, [])
    r = submit_request(c, ctx, "b32", true)
    key = r.key
    pid = send_in_process(r, false)
    assert_receive {:sent, ^pid, result, messages, {:trap_exit, false}}, 5_000
    assert result == missing
    assert result == {:error, :adapter_error, :ai_batch}
    assert messages == {:messages, []}
    assert_receive {AiBatch, ^key, {:outcome, "att-1", @missing}}, 1_000
    assert Process.alive?(pid)
    send(pid, :done)
    assert calls(:submit) == 0
    refute_received :credential_read
    flush()
  end

  # The review cases: total_timeout_ms 1,000; ELZ-507's second bound is
  # 5,000 ms; the test adds a scheduling margin of 1,000 ms (the test's, not
  # a property).
  @short [receive_timeout_ms: 1_000, total_timeout_ms: 1_000]
  @start_budget [receive_timeout_ms: 1_000, total_timeout_ms: 4_000]
  @second_bound 5_000
  @margin 1_000

  # A process of the test, killed when the test ends.
  defp owned(pid) do
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # A status read in a process of its own that reports its result, its
  # elapsed time, its messages and its monitors; the test waits for it with
  # its own bound.
  defp probe(c), do: probe_run(fn -> AiBatch.status(c, @job) end)

  # `fun` (a read or a send) in a process of its own, reported as probe/1 is.
  defp probe_run(fun) do
    test = self()

    owned(
      spawn(fn ->
        started = System.monotonic_time(:millisecond)
        result = fun.()
        elapsed = System.monotonic_time(:millisecond) - started

        send(
          test,
          {:probed, result, elapsed, Process.info(self(), :messages),
           Process.info(self(), :monitors)}
        )
      end)
    )
  end

  defp probed(bound) do
    assert_receive {:probed, result, elapsed, messages, monitors}, bound
    assert messages == {:messages, []}, inspect(messages)
    assert monitors == {:monitors, []}, inspect(monitors)
    {result, elapsed}
  end

  # A status read run in a Task: {result, the Task's messages and monitors at
  # return}, or nil when the Task gives no reply within `bound`.
  defp task_read(c, bound) do
    task =
      Task.async(fn ->
        result = AiBatch.status(c, @job)
        {result, Process.info(self(), :messages), Process.info(self(), :monitors)}
      end)

    case Task.yield(task, bound) || Task.shutdown(task, :brutal_kill) do
      {:ok, reply} -> reply
      _ -> nil
    end
  end

  # Claims to be a Task.Supervisor. It traps exits, so it lives on through
  # its child's exit. On {:start_task, args, _, _} it starts the real child
  # with `apply(Task.Supervised, :start_link, args)`, lets it identify itself,
  # reports it, and answers `reply.(child, caller)`; `{:delay, ms, answer}`
  # answers after `ms`. It reports the release, {:terminate_child, pid}, as
  # {:release, pid} and answers it by ending that pid and replying :ok (or
  # {:error, :not_found}); with `release: :silent` it never answers it.
  defp stand_in(test, reply, opts \\ []) do
    release = Keyword.get(opts, :release, :answer)

    pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :stand_in_ready)

        receive do
          {:"$gen_call", {caller, _} = from, {:start_task, args, _, _}} ->
            {:ok, child} = apply(Task.Supervised, :start_link, args)
            settle(child)
            send(test, {:child, child})

            case reply.(child, caller) do
              {:delay, ms, answer} ->
                Process.sleep(ms)
                GenServer.reply(from, answer)

              answer ->
                GenServer.reply(from, answer)
            end

            stand_in_loop(test, [child], release)
        end
      end)

    assert_receive :stand_in_ready, 5_000
    owned(pid)
  end

  defp stand_in_loop(test, children, release) do
    receive do
      {:"$gen_call", from, {:terminate_child, pid}} ->
        send(test, {:release, pid})

        cond do
          release == :silent ->
            :ok

          pid in children ->
            Process.unlink(pid)
            Process.exit(pid, :kill)
            GenServer.reply(from, :ok)

          true ->
            GenServer.reply(from, {:error, :not_found})
        end

        stand_in_loop(test, children -- [pid], release)

      _ ->
        stand_in_loop(test, children, release)
    end
  end

  # Waits, within `ms`, until the suspended guard's queue holds the caller's
  # stop (`{ref, :stop}`, runtime/bounded-call's stop message); fails the
  # test otherwise.
  defp await_stop(guard, ms) do
    await_stop_until(guard, System.monotonic_time(:millisecond) + ms)
  end

  defp await_stop_until(guard, until) do
    {:messages, messages} = Process.info(guard, :messages)

    cond do
      Enum.any?(messages, &match?({ref, :stop} when is_reference(ref), &1)) ->
        :ok

      System.monotonic_time(:millisecond) >= until ->
        flunk("no stop reached the guard: #{inspect(messages)}")

      true ->
        Process.sleep(10)
        await_stop_until(guard, until)
    end
  end

  # Each link of the calling process is removed.
  defp unlink_all do
    {:links, links} = Process.info(self(), :links)
    Enum.each(links, &Process.unlink/1)
  end

  defp other_loop(seen) do
    receive do
      {:dump, ref, pid} ->
        send(pid, {ref, Enum.reverse(seen)})
        other_loop(seen)

      m ->
        other_loop([m | seen])
    end
  end

  test "B33 start_reply_names_another_process (#1340 case 1): the start does not commit; the plain form makes the one call; the named process gets nothing",
       ctx do
    test = self()

    # Records every message it receives and every exit signal (it traps
    # exits); {:dump, ref, pid} is answered with what it recorded before it.
    other =
      owned(
        spawn(fn ->
          Process.flag(:trap_exit, true)
          other_loop([])
        end)
      )

    sup = stand_in(test, fn _child, _caller -> {:ok, other} end)
    c = config(ctx, fn op, arg -> answer(op, arg) end, @short ++ [call_supervisor: sup])
    assert {result, messages, monitors} = task_read(c, 1_000 + 1_000)
    assert result == {:ok, %{state: :ending}}
    assert {messages, monitors} == {{:messages, []}, {:monitors, []}}
    assert calls(:status) == 1
    assert_receive {:child, child}, 1_000
    # The uncommitted child was released through the stand-in, which lived on.
    assert_received {:release, ^child}
    refute Process.alive?(child)
    assert Process.alive?(sup)
    ref = make_ref()
    send(other, {:dump, ref, self()})
    assert_receive {^ref, []}, 1_000
    assert Process.alive?(other)
    flush()
  end

  test "B34 provider_unlinks_itself (#1340 case 2): a callback that unlinks itself and returns gives its answer, with and without the option",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    respond = fn :status, _ ->
      send(test, {:reported, self()})
      unlink_all()
      {:ok, :ending}
    end

    for extra <- [[], [call_supervisor: sup]] do
      c = config(ctx, respond, @short ++ extra)
      assert {result, messages, monitors} = task_read(c, 1_000 + 1_000)
      assert result == {:ok, %{state: :ending}}, inspect(extra)
      assert {messages, monitors} == {{:messages, []}, {:monitors, []}}
      assert calls(:status) == 1
      assert_received {:reported, callback}
      refute Process.alive?(callback)
      if extra != [], do: assert(Task.Supervisor.children(sup) == [])
    end

    flush()
  end

  test "B35 abandoned_start_leaves_nothing: non-pid or caller start replies and a dying supervisor give the answer with one call",
       ctx do
    test = self()
    respond = fn op, arg -> answer(op, arg) end

    for reply <- [
          fn _, _ -> {:ok, nil} end,
          fn _, _ -> {:ok, :undefined} end,
          fn _, caller -> {:ok, caller} end
        ] do
      sup = stand_in(test, reply)
      probe(config(ctx, respond, @short ++ [call_supervisor: sup]))
      {result, _} = probed(1_000 + @second_bound + @margin)
      assert result == {:ok, %{state: :ending}}
      assert calls(:status) == 1
      assert_receive {:child, child}, 1_000
      assert_received {:release, ^child}
      refute Process.alive?(child)
      assert Process.alive?(sup)
    end

    dying = owned(dying_supervisor(test))
    probe(config(ctx, respond, @short ++ [call_supervisor: dying]))
    {result, _} = probed(1_000 + @second_bound + @margin)
    assert result == {:ok, %{state: :ending}}
    assert calls(:status) == 1
    # The real child that the dying stand-in started never ran the callback
    # and has ended.
    assert_receive {:first_guard, child}, 1_000
    _ = down(child)
    refute Process.alive?(dying)
    flush()
  end

  test "B36 forged_identification: a forger not linked to the guard does not commit; the plain form makes the one call at once",
       ctx do
    test = self()

    forger =
      owned(
        spawn(fn ->
          Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
          send(test, :forger_ready)

          receive do
            {:"$gen_call", from,
             {:start_task, [_owner, _callers, {:erlang, :apply, [body, []]}], _, _}} ->
              {:env, env} = :erlang.fun_info(body, :env)
              guard = Enum.find(env, &is_pid/1)
              tag = Enum.find(env, &is_reference/1)
              send(guard, {tag, :work, self()})
              GenServer.reply(from, {:ok, self()})
              Process.sleep(:infinity)
          end
        end)
      )

    assert_receive :forger_ready, 5_000

    probe(
      config(ctx, fn op, arg -> answer(op, arg) end, @start_budget ++ [call_supervisor: forger])
    )

    {result, elapsed} = probed(4_000 + @second_bound + @margin)
    assert result == {:ok, %{state: :ending}}
    assert elapsed < 2_000, inspect(elapsed)
    assert calls(:status) == 1
    flush()
  end

  # A callback that reports {:entered, itself, its guard} and waits for :go.
  defp entered(test) do
    fn op, arg ->
      send(test, {:entered, self(), guard_of(self())})

      receive do
        :go -> answer(op, arg)
      end
    end
  end

  test "B37 result_behind_the_stop: an answer after the stop was queued is the result, with and without the option, and for a cancel write",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    runs =
      for extra <- [[], [call_supervisor: sup]] do
        {extra, fn c -> {probe(c), nil} end}
      end ++
        [
          {[],
           fn c ->
             req = direct_cancel(c, "b37-cancel")
             {probe_run(fn -> Elzoo.AiBatch.CancelAdapter.send_effect(req) end), req.key}
           end}
        ]

    for {{extra, run}, i} <- Enum.with_index(runs) do
      c = config(ctx, entered(test), @short ++ extra)
      {_prober, key} = run.(c)
      assert_receive {:entered, callback, guard}, 5_000
      :erlang.suspend_process(guard)
      # The stop from the caller, at the bound.
      await_stop(guard, 1_000 + @margin)
      send(callback, :go)
      _ = down(callback)
      :erlang.resume_process(guard)
      {result, elapsed} = probed(@second_bound + @margin)
      assert elapsed >= 1_000 and elapsed <= 1_000 + @second_bound, inspect(elapsed)

      if i < 2 do
        assert result == {:ok, %{state: :ending}}, inspect({extra, result})
      else
        assert is_map(result), inspect(result)

        assert_receive {AiBatch, ^key, {:outcome, "att-1", {:cancelled, :ending}}},
                       1_000
      end
    end

    assert calls(:status) == 2
    assert calls(:cancel) == 1
    flush()
  end

  test "B38 suspended_guard_is_killed: timeout within the second bound, callback and guard dead, with and without the option",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for extra <- [[], [call_supervisor: sup]] do
      respond = fn _, _ ->
        send(test, {:entered, self(), guard_of(self())})
        receive(do: (:never -> :ok))
      end

      probe(config(ctx, respond, @short ++ extra))
      assert_receive {:entered, callback, guard}, 5_000
      :erlang.suspend_process(guard)
      {result, elapsed} = probed(1_000 + @second_bound + @margin)
      assert result == {:error, :timeout}
      assert elapsed <= 1_000 + @second_bound + @margin, inspect(elapsed)
      refute Process.alive?(callback)
      refute Process.alive?(guard)
    end

    assert calls(:status) == 2
    flush()
  end

  test "B39 guard_killed_mid_call and guard_killed_in_the_stop_wait: provider_error within 2,000 ms of the kill, the trapping callback dead",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for extra <- [[], [call_supervisor: sup]], phase <- [:mid_call, :stop_wait] do
      respond = fn _, _ ->
        Process.flag(:trap_exit, true)
        send(test, {:entered, self(), guard_of(self())})
        receive(do: (:never -> :ok))
      end

      probe(config(ctx, respond, @short ++ extra))
      assert_receive {:entered, callback, guard}, 5_000

      if phase == :stop_wait do
        :erlang.suspend_process(guard)
        await_stop(guard, 1_000 + @margin)
      end

      killed_at = System.monotonic_time(:millisecond)
      Process.exit(guard, :kill)
      {result, _} = probed(2_000)
      assert result == {:error, :provider_error}, inspect({extra, phase, result})
      assert System.monotonic_time(:millisecond) - killed_at <= 2_000
      refute Process.alive?(callback), inspect({extra, phase})
    end

    assert calls(:status) == 4
    flush()
  end

  test "B40 unlinked_then_stalls: a callback that unlinks itself and blocks is a timeout within 2,000 ms, the callback dead, in both forms",
       ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    respond = fn _, _ ->
      unlink_all()
      send(test, {:reported, self()})
      receive(do: (:never -> :ok))
    end

    for extra <- [[], [call_supervisor: sup]] do
      probe(config(ctx, respond, @short ++ extra))
      {result, elapsed} = probed(2_000 + @margin)
      assert result == {:error, :timeout}, inspect({extra, result})
      assert elapsed <= 2_000, inspect(elapsed)
      assert_received {:reported, callback}
      refute Process.alive?(callback)
    end

    assert calls(:status) == 2
    flush()
  end

  ## The budget at the start and at the fallback (ELZ-507 P4, P6a)

  test "B41 a start refused 2,400 ms into the budget: the plain run gets only the time left of total_timeout_ms",
       ctx do
    test = self()
    sup = stand_in(test, fn _child, _caller -> {:delay, 2_400, {:error, :max_children}} end)

    probe(config(ctx, stall(test), @start_budget ++ [call_supervisor: sup]))

    {result, elapsed} = probed(4_000 + @second_bound + @margin)
    assert result == {:error, :timeout}
    # About 4,000 ms; a full new budget for the plain run would give about
    # 6,400 ms.
    assert elapsed >= 4_000 and elapsed < 5_200, inspect(elapsed)
    assert calls(:status) == 1
    flush()
  end

  test "B42 a release the stand-in never answers exhausts the budget: a timeout within the second bound and no callback",
       ctx do
    test = self()
    sup = stand_in(test, fn _child, _caller -> {:ok, nil} end, release: :silent)
    probe(config(ctx, fn op, arg -> answer(op, arg) end, @short ++ [call_supervisor: sup]))
    {result, elapsed} = probed(1_000 + @second_bound + @margin)
    # The :not_started comes only after the guard's cleanup bound, past the
    # deadline, so no time is left and the plain run never starts the callback.
    assert result == {:error, :timeout}
    assert elapsed <= 1_000 + @second_bound + @margin, inspect(elapsed)
    assert_received {:child, child}
    assert_received {:release, ^child}
    refute Process.alive?(child)
    assert calls(:status) == 0
    flush()
  end

  test "B43 a start request queued in a suspended Task.Supervisor at the bound is a timeout; the late start never invokes the callback",
       ctx do
    {:ok, sup} = Task.Supervisor.start_link()
    :erlang.suspend_process(sup)
    probe(config(ctx, fn op, arg -> answer(op, arg) end, @short ++ [call_supervisor: sup]))
    {result, elapsed} = probed(1_000 + @second_bound + @margin)
    assert result == {:error, :timeout}
    assert elapsed < 1_000 + @margin, inspect(elapsed)
    # The start request reached the suspended supervisor and waits there.
    {:messages, queued} = Process.info(sup, :messages)

    assert Enum.any?(queued, &match?({:"$gen_call", _, {:start_task, _, _, _}}, &1)),
           inspect(queued)

    :erlang.resume_process(sup)
    # The late child links to a guard that is gone, returns without running
    # the callback and ends; ELZ-507 lets it end after the return.
    assert no_children(sup, 2_000)
    refute_receive {:call, :status, _}, 500
    assert calls(:status) == 0
    flush()
  end

  defp no_children(sup, ms) do
    cond do
      Task.Supervisor.children(sup) == [] -> true
      ms <= 0 -> false
      true -> Process.sleep(20) && no_children(sup, ms - 20)
    end
  end

  ## The store fetch with a remote supervisor

  # A loopback peer node with this build's code paths and the test helper
  # loaded; the local node is started with distribution.
  defp peer! do
    unless Node.alive?() do
      _ = System.cmd("epmd", ["-daemon", "-address", "127.0.0.1"])
      name = :"elzoo_ai_batch_test_#{System.unique_integer([:positive])}@127.0.0.1"

      case Node.start(name, name_domain: :longnames) do
        {:ok, _} -> on_exit(fn -> Node.stop() end)
        other -> flunk("distribution did not start on 127.0.0.1: #{inspect(other)}")
      end
    end

    {:ok, peer, node} =
      :peer.start_link(%{
        name: :"elzoo_ai_batch_peer_#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    # The peer may already be gone when the test ends.
    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end
    end)

    {:ok, _} = rpc!(node, Application, :ensure_all_started, [:elixir])
    helper = Path.expand("../support/ai_batch_test_helper.exs", __DIR__)
    _ = rpc!(node, Code, :require_file, [helper])
    node
  end

  # Every call to the peer is bounded locally.
  defp rpc!(node, m, f, a), do: :erpc.call(node, m, f, a, 10_000)

  test "B44 a store registered by name on the caller's node with a remote Task.Supervisor: the fetch stays local, the submit runs on the peer",
       ctx do
    test = self()
    node = peer!()

    {_pid, _} =
      rpc!(node, Code, :eval_string, [
        "{:ok, p} = Task.Supervisor.start_link(name: :b44_remote_sup); Process.unlink(p); p"
      ])

    :ok = rpc!(node, :persistent_term, :put, [{Elzoo.AiBatch.RemoteScript, :test}, test])
    store = :b44_store
    start_supervised!({Staging, [name: store]}, id: :b44_store)

    opts =
      Keyword.merge(options(ctx, &Elzoo.AiBatch.RemoteScript.respond/2),
        submissions: {Staging, store},
        credentials: fn -> {:ok, @secret} end
      )

    for target <- [{:b44_remote_sup, node}] do
      {:ok, c} =
        AiBatch.configure(opts ++ Conformance.deadline_options() ++ [call_supervisor: target])

      {:ok, a} =
        AiBatch.admit_submit(
          c,
          Conformance.submit_declaration(Conformance.submission(@model), "b44", 10_000)
        )

      :ok = Staging.put(store, a)

      r = %{
        context: c,
        key: a.key,
        attempt_id: "att-1",
        arguments: a.arguments,
        binding: Elzoo.AiBatch.TestSubmitBinding.__effect_intent_binding__().digest
      }

      key = a.key
      result = Elzoo.AiBatch.SubmitAdapter.send_effect(r)
      assert is_map(result), inspect(result)

      assert_receive {AiBatch, ^key,
                      {:outcome, "att-1",
                       {:submitted, %{job_ref: %{provider_job_id: "job-1"}, orphans: []}}}},
                     1_000

      assert_received {:remote_call, :submit, call, ^node}
      refute rpc!(node, Process, :alive?, [call])
      assert calls(:submit) == 1
    end

    flush()
  end
end
