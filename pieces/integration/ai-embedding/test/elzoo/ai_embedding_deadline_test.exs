# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_embedding_test_helper.exs", __DIR__)

defmodule Elzoo.AiEmbeddingDeadlineTest do
  # The total deadline of one provider call (`total_timeout_ms`), with the
  # scripted test provider and the EffectIntent owner on the volatile Memory
  # store (no database).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Elzoo.AiEmbedding
  alias Elzoo.AiEmbedding.{Adapter, Conformance, Sink, TestHelper}
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost
  alias Elzoo.DurableLog.Memory

  @secret "sk-test-SECRET-d17"

  setup do
    %{intents: start_supervised!({Task.Supervisor, name: nil}, id: :intent)}
  end

  defp request, do: Conformance.request(:stall_past_total, "test-embed", nil)

  defp unit(i), do: for(k <- 0..3, do: if(k == i, do: 1.0, else: 0.0))

  defp answer(req) do
    {:ok,
     {:raw, TestHelper.raw(for(i <- 0..(length(req.inputs) - 1), do: %{index: i, vector: unit(i)}))}}
  end

  defp config(respond, extra \\ Conformance.deadline_options()) do
    parent = self()

    {:ok, c} =
      AiEmbedding.configure(
        [
          binding: Elzoo.AiEmbedding.TestBinding,
          tenant: "tenant-a",
          provider: Elzoo.AiEmbedding.TestProvider,
          provider_config: %{parent: parent, respond: respond},
          credentials: fn -> {:ok, @secret} end,
          models: ["test-embed"],
          sink: Sink.to_pid(parent)
        ] ++ extra
      )

    c
  end

  defp owner(c, admission, ctx) do
    memory =
      start_supervised!({Memory, fold: Intent.fold(c.binding), limits: Intent.limits()},
        id: make_ref()
      )

    host =
      start_supervised!({Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
        id: make_ref()
      )

    {:ok, pid} =
      Intent.start_link(
        binding: c.binding,
        identity: admission.identity,
        arguments: admission.arguments,
        deadline: admission.deadline,
        clock: fn -> 100 end,
        store: Memory.store(memory),
        host: {StoreHost, %{store: Memory.store(host), authorize: fn _, _ -> :fresh end}},
        task_supervisor: ctx.intents,
        adapter_context: c,
        allow_volatile: true
      )

    pid
  end

  # One dispatch through the owner; returns the delivery, the ms from
  # `:dispatch` to the delivery and the pid that ran `call/2`.
  defp dispatch(c, ctx, ref) do
    {:ok, a} = AiEmbedding.admission(c, Conformance.declaration(request(), ref, 10_000))
    pid = owner(c, a, ctx)
    started = System.monotonic_time(:millisecond)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    key = a.key
    assert_receive {AiEmbedding, ^key, delivery}, 10_000
    elapsed = System.monotonic_time(:millisecond) - started
    assert_received {:call, @secret, 1_000}
    # One send: no second call of the provider for this dispatch.
    assert calls() == 0
    caller = receive(do: ({:caller, p} -> p), after: (0 -> nil))
    {delivery, elapsed, caller}
  end

  defp calls do
    receive do
      {:call, _, _} -> 1 + calls()
    after
      0 -> 0
    end
  end

  defp send_effect(c) do
    {:ok, a} = AiEmbedding.admission(c, Conformance.declaration(request(), "direct", 10_000))

    Adapter.send_effect(%{
      context: c,
      key: a.key,
      attempt_id: "att-1",
      arguments: a.arguments,
      binding: Elzoo.AiEmbedding.TestBinding.__effect_intent_binding__().digest
    })
  end

  # Drops the messages of a direct send_effect/1 so the next dispatch counts
  # only its own call.
  defp drain do
    receive do
      {:call, _, _} -> drain()
      {:caller, _} -> drain()
    after
      0 -> :ok
    end
  end

  defp stall(test) do
    fn _req ->
      send(test, {:caller, self()})
      Process.sleep(20_000)
      {:transport, :timeout}
    end
  end

  test "D1 a call that never returns is unknown{timeout} at total_timeout_ms; its process is dead at delivery; the kit check passes",
       ctx do
    c = config(stall(self()))
    [%{id: id}] = Conformance.deadline_scenarios()

    {delivery, elapsed, caller} = dispatch(c, ctx, "stall")
    assert {:outcome, _, {:unknown, :timeout}} = delivery
    assert elapsed >= 2_000 and elapsed <= 3_000, "elapsed #{elapsed} ms"
    assert is_pid(caller) and not Process.alive?(caller)

    assert :ok ==
             Conformance.check_deadline(id, delivery, 1, %{
               elapsed_ms: elapsed,
               exchange_stopped: not Process.alive?(caller)
             })

    # The send result is the timeout failure, mapped by the Binding to
    # timed_out / unknown / unclassified.
    assert {:error, :timeout, :ai_embedding} == send_effect(config(stall(self())))
  end

  test "D2 a call that drips below the receive timeout is still ended by the total bound; nothing runs after the delivery",
       ctx do
    test = self()

    drip = fn _req ->
      send(test, {:caller, self()})

      Stream.repeatedly(fn ->
        Process.sleep(Conformance.drip_interval_ms()) && send(test, :tick)
      end)
      |> Stream.run()
    end

    {delivery, elapsed, caller} = dispatch(config(drip), ctx, "drip")
    assert {:outcome, _, {:unknown, :timeout}} = delivery
    assert elapsed <= 3_000
    refute Process.alive?(caller)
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

  test "D3 a call that answers within the bound completes normally", ctx do
    slow = fn req ->
      Process.sleep(1_500)
      answer(req)
    end

    {delivery, elapsed, _} = dispatch(config(slow), ctx, "slow")
    assert {:outcome, _, {:completed, %{embeddings: [_, _, _]}}} = delivery
    assert elapsed >= 1_500
  end

  test "D4 a raise, throw or exit inside call/2 is the adapter_error tag (Contract outcome unknown{provider_error}); the send task returns; no credential in logs",
       ctx do
    for {kind, i} <- Enum.with_index([:raise, :throw, :exit]) do
      fail = fn _req ->
        case kind do
          :raise -> raise "boom " <> @secret
          :throw -> throw({:boom, @secret})
          :exit -> exit({:boom, @secret})
        end
      end

      log =
        capture_log([level: :debug], fn ->
          {delivery, _, _} = dispatch(config(fail), ctx, "fail-#{i}")
          # The tag adapter_error is Contract outcome unknown{provider_error}.
          assert {:outcome, _, {:unknown, :provider_error}} = delivery
          assert {:error, :adapter_error, :ai_embedding} == send_effect(config(fail))
          drain()

          # A sender with either trap-exit flag keeps it, and its mailbox is
          # empty after the return.
          for trap <- [false, true] do
            r = req(config(fail), "fail-#{i}-#{trap}")
            test = self()

            spawn(fn ->
              Process.flag(:trap_exit, trap)
              result = Adapter.send_effect(r)

              send(
                test,
                {:trapped, result, Process.info(self(), :trap_exit),
                 Process.info(self(), :messages)}
              )
            end)

            assert_receive {:trapped, result, flag, left}, 5_000
            assert result == {:error, :adapter_error, :ai_embedding}
            assert flag == {:trap_exit, trap}, inspect({kind, trap})
            assert left == {:messages, []}, inspect({kind, trap, left})
            drain()
          end
        end)

      refute log =~ @secret
    end

    log =
      capture_log([level: :debug], fn ->
        assert {:error, :timeout, :ai_embedding} == send_effect(config(stall(self())))
      end)

    refute log =~ @secret
  end

  test "D5 total_timeout_ms: 1..3,600,000, default 600,000, no ordering rule against receive_timeout_ms" do
    base = [
      binding: Elzoo.AiEmbedding.TestBinding,
      tenant: "tenant-a",
      provider: Elzoo.AiEmbedding.TestProvider,
      credentials: fn -> {:ok, @secret} end,
      models: ["test-embed"],
      sink: fn _, _ -> :ok end
    ]

    assert {:ok, %{total_timeout_ms: 600_000}} = AiEmbedding.configure(base)

    for ok <- [1, 3_600_000] do
      assert {:ok, %{total_timeout_ms: ^ok}} =
               AiEmbedding.configure(base ++ [total_timeout_ms: ok])
    end

    assert {:ok, %{receive_timeout_ms: 600_000, total_timeout_ms: 1_000}} =
             AiEmbedding.configure(base ++ [receive_timeout_ms: 600_000, total_timeout_ms: 1_000])

    for bad <- [0, 3_600_001, 1.0, :infinity, nil, "1000"] do
      assert {:error, :configuration} = AiEmbedding.configure(base ++ [total_timeout_ms: bad])
    end
  end

  test "D6 the kit resolves the deadline id and keeps scenarios/0 and ids/0 unchanged; check_deadline refuses each missing condition" do
    [%{id: id, inputs: 3, stub: :stall}] = Conformance.deadline_scenarios()
    refute id in Conformance.ids()
    refute Enum.any?(Conformance.scenarios(), &(&1.id == id))
    assert length(Conformance.scenarios()) == 18
    assert %{"inputs" => [_, _, _]} = Conformance.request(id, "m", nil)
    assert Conformance.stub(id, 4) == :stall
    assert length(Conformance.items(id, 4)) == 3
    assert Conformance.drip_interval_ms() == 250
    assert Conformance.deadline_options() == [receive_timeout_ms: 1_000, total_timeout_ms: 2_000]

    good = {:outcome, "a", {:unknown, :timeout}}
    seen = %{elapsed_ms: 2_100, exchange_stopped: true}
    assert :ok == Conformance.check_deadline(id, good, 1, seen)
    assert {:error, ^id, {:requests, 2}} = Conformance.check_deadline(id, good, 2, seen)

    assert {:error, ^id, :outcome} =
             Conformance.check_deadline(id, {:outcome, "a", {:unknown, :transport}}, 1, seen)

    assert {:error, ^id, :elapsed} =
             Conformance.check_deadline(id, good, 1, %{seen | elapsed_ms: 3_001})

    assert {:error, ^id, :exchange_running} =
             Conformance.check_deadline(id, good, 1, %{seen | exchange_stopped: false})

    assert {:error, :other, :unknown_scenario} = Conformance.check_deadline(:other, good, 1, seen)
    # check/4 is for scenarios/0 only and refuses the deadline id explicitly.
    assert {:error, ^id, :unknown_scenario} = Conformance.check(id, good, 1, 4)
  end

  test "D7 an exit of the call process before the bound (a crashed linked process, a kill) is the tag adapter_error and reaches the sink; the send task survives",
       ctx do
    test = self()

    linked_crash = fn _req ->
      send(test, {:caller, self()})
      spawn_link(fn -> exit({:boom, @secret}) end)
      Process.sleep(20_000)
      {:transport, :timeout}
    end

    self_kill = fn _req ->
      send(test, {:caller, self()})
      Process.exit(self(), :kill)
      Process.sleep(20_000)
      {:transport, :timeout}
    end

    for {respond, i} <- Enum.with_index([linked_crash, self_kill]) do
      log =
        capture_log([level: :debug], fn ->
          {delivery, elapsed, caller} = dispatch(config(respond), ctx, "early-#{i}")
          # The tag adapter_error is Contract outcome unknown{provider_error}.
          assert {:outcome, _, {:unknown, :provider_error}} = delivery
          assert elapsed < 1_500, "elapsed #{elapsed} ms"
          refute Process.alive?(caller)
          assert {:error, :adapter_error, :ai_embedding} == send_effect(config(respond))
          drain()
        end)

      refute log =~ @secret
    end

    # The process that ran send_effect/1 keeps no reply, :DOWN or :EXIT
    # message of the call, and its trap-exit flag is unchanged.
    {:messages, messages} = Process.info(self(), :messages)

    assert Enum.filter(messages, fn
             {:EXIT, _, _} -> true
             {:DOWN, _, _, _, _} -> true
             {ref, _} when is_reference(ref) -> true
             _ -> false
           end) == []

    assert Process.info(self(), :trap_exit) == {:trap_exit, false}
  end

  test "D8 a send task shut down or killed while the call runs takes the call process with it; no orphan",
       _ctx do
    test = self()

    for reason <- [:shutdown, :kill, {:shutdown, :owner}] do
      c = config(stall(test))
      sender = spawn(fn -> send(test, {:sent, send_effect(c)}) end)
      assert_receive {:caller, caller}, 2_000
      call_ref = Process.monitor(caller)
      sender_ref = Process.monitor(sender)
      Process.exit(sender, reason)
      expected = if reason == :kill, do: :killed, else: reason
      assert_receive {:DOWN, ^sender_ref, :process, ^sender, ^expected}, 1_000
      assert_receive {:DOWN, ^call_ref, :process, ^caller, _}, 1_000
      refute_received {:sent, _}
    end

    # A normal exit signal from another process is ignored, as without trapping.
    c = config(stall(test), receive_timeout_ms: 1_000, total_timeout_ms: 1_000)
    sender = spawn(fn -> send(test, {:sent, send_effect(c)}) end)
    assert_receive {:caller, _}, 2_000
    Process.exit(sender, :normal)
    assert_receive {:sent, {:error, :timeout, :ai_embedding}}, 3_000
  end

  test "D9 the send task is never linked to the call and its trap-exit flag is never changed during the call",
       ctx do
    test = self()

    observe = fn req ->
      [owner | _] = Process.get(:"$callers")
      {:links, links} = Process.info(owner, :links)
      send(test, {:seen, owner, Process.info(owner, :trap_exit), self() in links})
      answer(req)
    end

    {delivery, _, _} = dispatch(config(observe), ctx, "observe")
    assert {:outcome, _, {:completed, _}} = delivery
    assert_received {:seen, owner, {:trap_exit, false}, false}
    assert is_pid(owner)
  end

  test "D10 stress (D9 is the design control): an exit signal mid-call kills the send task and the call; after return it finds no :EXIT; plus a jittered stress",
       _ctx do
    test = self()

    # The call reports :entered and then waits for :go, so the test knows
    # whether the signal comes during the call or after the send returned.
    c =
      config(fn req ->
        send(test, {:entered, self()})

        receive do
          :go -> answer(req)
        end
      end)

    drain()

    start = fn ->
      spawn(fn ->
        result = send_effect(c)
        {:messages, messages} = Process.info(self(), :messages)
        send(test, {:done, self(), result, messages, Process.info(self(), :trap_exit)})

        receive do
          :never -> :ok
        end
      end)
    end

    # 100 signals during the call: each send task dies with :shutdown and its
    # call process dies with it.
    for _ <- 1..100 do
      sender = start.()
      sender_ref = Process.monitor(sender)
      assert_receive {:entered, call}, 5_000
      call_ref = Process.monitor(call)
      Process.exit(sender, :shutdown)
      assert_receive {:DOWN, ^sender_ref, :process, ^sender, :shutdown}, 5_000
      assert_receive {:DOWN, ^call_ref, :process, ^call, _}, 5_000
      refute_received {:done, ^sender, _, _, _}
    end

    # 100 signals after the send returned: each returns its result with
    # trap-exit false and no :EXIT message, then dies with :shutdown.
    for _ <- 1..100 do
      sender = start.()
      sender_ref = Process.monitor(sender)
      assert_receive {:entered, call}, 5_000
      send(call, :go)
      assert_receive {:done, ^sender, result, messages, trap}, 5_000
      assert is_map(result)
      assert trap == {:trap_exit, false}
      assert messages == [], inspect(messages)
      Process.exit(sender, :shutdown)
      assert_receive {:DOWN, ^sender_ref, :process, ^sender, :shutdown}, 5_000
    end

    # Jittered stress, no threshold: 500 signals 0..2 ms after the start of a
    # send whose call answers at once; every run either dies with the signal
    # or returns clean.
    quick = config(fn req -> answer(req) end)

    for i <- 1..500 do
      sender =
        spawn(fn ->
          result = send_effect(quick)
          {:messages, messages} = Process.info(self(), :messages)
          send(test, {:done, self(), result, messages, Process.info(self(), :trap_exit)})
        end)

      sender_ref = Process.monitor(sender)
      spin(rem(i * 37, 2_000))
      Process.exit(sender, :shutdown)

      receive do
        {:done, ^sender, result, messages, trap} ->
          assert is_map(result)
          assert trap == {:trap_exit, false}
          assert messages == [], inspect(messages)
          assert_receive {:DOWN, ^sender_ref, :process, ^sender, reason}, 5_000
          # :noproc: it had already ended normally when the monitor was set.
          assert reason in [:normal, :shutdown, :noproc]

        {:DOWN, ^sender_ref, :process, ^sender, :shutdown} ->
          :ok
      after
        5_000 -> flunk("run #{i}: no end of the sender")
      end
    end

    flush_all()
  end

  # Busy-waits `us` microseconds (Process.sleep/1 has millisecond steps).
  defp spin(us) do
    until = System.monotonic_time(:microsecond) + us
    spin_until(until)
  end

  defp spin_until(until) do
    if System.monotonic_time(:microsecond) < until, do: spin_until(until), else: :ok
  end

  defp flush_all do
    receive do
      _ -> flush_all()
    after
      0 -> :ok
    end
  end

  # ---- call_supervisor, through runtime/bounded-call -------------------

  # Tests that hold a call use a total bound no case reaches.
  @held [receive_timeout_ms: 1_000, total_timeout_ms: 60_000]
  # The review cases: total_timeout_ms 1,000; ELZ-507's second bound is
  # 5,000 ms; the test adds a scheduling margin of 1,000 ms (the test's, not
  # a property).
  @short [receive_timeout_ms: 1_000, total_timeout_ms: 1_000]
  @start_budget [receive_timeout_ms: 1_000, total_timeout_ms: 4_000]
  @second_bound 5_000
  @margin 1_000

  @task_supervisor {:supervisor, Task.Supervisor, 1}

  defp task_supervisor?(pid) do
    :erlang.process_info(pid, {:dictionary, :"$initial_call"}) ==
      {{:dictionary, :"$initial_call"}, @task_supervisor}
  catch
    _, _ -> false
  end

  # The call's guard: the call process's link that is not a supervisor.
  defp guard_of(call) do
    {:links, links} = Process.info(call, :links)
    [guard] = Enum.reject(links, &task_supervisor?/1)
    guard
  end

  # A call that reports {:entered, itself, its guard} and blocks until :go.
  # With `trap` it traps exits first.
  defp held(test, extra, trap \\ false) do
    config(
      fn req ->
        if trap, do: Process.flag(:trap_exit, true)
        send(test, {:entered, self(), guard_of(self())})

        receive do
          :go -> answer(req)
        end
      end,
      @held ++ extra
    )
  end

  defp req(c, ref) do
    {:ok, a} = AiEmbedding.admission(c, Conformance.declaration(request(), ref, 10_000))

    %{
      context: c,
      key: a.key,
      attempt_id: "att-1",
      arguments: a.arguments,
      binding: Elzoo.AiEmbedding.TestBinding.__effect_intent_binding__().digest
    }
  end

  # Runs send_effect/1 as a task of `sup`, as the EffectIntent owner does.
  defp run_under(sup, c, ref) do
    test = self()
    r = req(c, ref)
    task = Task.Supervisor.async_nolink(sup, fn -> send(test, {:sent, Adapter.send_effect(r)}) end)
    assert_receive {:entered, call, guard}, 5_000
    {task.pid, call, guard}
  end

  # Runs send_effect/1 in a process outside any supervisor.
  defp run_outside(c, ref, ancestors \\ nil) do
    test = self()
    r = req(c, ref)

    pid =
      spawn(fn ->
        if ancestors, do: Process.put(:"$ancestors", ancestors)
        send(test, {:sent, Adapter.send_effect(r)})
      end)

    assert_receive {:entered, call, guard}, 5_000
    {pid, call, guard}
  end

  defp down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
    reason
  end

  defp stop_async(sup, call) do
    test = self()

    spawn(fn ->
      :ok = Supervisor.stop(sup)
      send(test, {:stopped, Process.alive?(call)})
    end)
  end

  defp release(call) do
    send(call, :go)
    assert_receive {:sent, result}, 5_000
    assert is_map(result), inspect(result)
  end

  # A process the test spawned that would otherwise outlive it.
  defp owned(pid) do
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # A send in a process of its own that reports its result, its elapsed time,
  # its messages and its monitors; the test waits for it with its own bound.
  defp probe(r, ancestors \\ nil) do
    test = self()

    owned(
      spawn(fn ->
        if ancestors, do: Process.put(:"$ancestors", ancestors)
        started = System.monotonic_time(:millisecond)
        result = Adapter.send_effect(r)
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

  test "D11 default: the call takes no slot of the Task.Supervisor that runs the send",
       _ctx do
    test = self()
    c = held(test, [])
    {:ok, sup} = Task.Supervisor.start_link(max_children: 2)
    {_task, call, _guard} = run_under(sup, c, "d11")
    refute call in Task.Supervisor.children(sup)
    second = Task.Supervisor.async_nolink(sup, fn -> :second end)
    assert {:ok, :second} = Task.yield(second, 5_000)
    release(call)
    assert calls() == 1
    flush_all()
  end

  test "D12 named supervisor via :owner (send a task of sup): call is sup's child; stop or parent death ends only with the trapping call dead",
       _ctx do
    test = self()
    c = held(test, [call_supervisor: :owner], true)

    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    {_task, call, _guard} = run_under(sup, c, "d12-normal")
    assert call in Task.Supervisor.children(sup)
    send(call, :go)
    assert_receive {:sent, result}, 5_000
    assert is_map(result)
    _ = down(call)
    # Only the finished send task may still be listed.
    assert Enum.all?(Task.Supervisor.children(sup), &(&1 != call))

    {_task, call, _guard} = run_under(sup, c, "d12-stop")
    stop_async(sup, call)
    assert_receive {:stopped, false}, 10_000

    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link()
        send(test, {:sup, sup})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:sup, sup}, 5_000
    {_task, call, _guard} = run_under(sup, c, "d12-parent")
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 10_000
    refute Process.alive?(call)
    assert calls() == 3
    flush_all()
  end

  test "D13 named supervisor outside the send: stop or parent death ends only with the trapping call dead, send gets adapter_error; also under brutal_kill",
       _ctx do
    test = self()

    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    {_sender, call, _guard} = run_outside(held(test, [call_supervisor: sup], true), "d13-stop")
    assert call in Task.Supervisor.children(sup)
    stop_async(sup, call)
    assert_receive {:stopped, false}, 10_000
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 10_000

    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link()
        send(test, {:sup, sup})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:sup, sup}, 5_000
    {_sender, call, _guard} = run_outside(held(test, [call_supervisor: sup], true), "d13-parent")
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 10_000
    refute Process.alive?(call)
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 10_000

    {{:ok, brutal}, _} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Task.Supervisor.start_link(shutdown: :brutal_kill)
      end)

    Process.unlink(brutal)
    {_sender, call, _guard} = run_outside(held(test, [call_supervisor: brutal], true), "d13-brutal")
    stop_async(brutal, call)
    assert_receive {:stopped, false}, 10_000
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 10_000
    assert calls() == 3
    flush_all()
  end

  defmodule RaisingVia do
    def whereis_name(_), do: raise("lookup")
  end

  defmodule ExitingVia do
    def whereis_name(_), do: exit(:lookup)
  end

  # Claims to be a Task.Supervisor. It traps exits, so it lives on through
  # its child's exit. On {:start_task, args, _, _} it starts the real child
  # with `apply(Task.Supervised, :start_link, args)`, lets it identify itself,
  # reports it, and answers `reply.(child, caller)`; `{:delay, ms, answer}`
  # answers after `ms`. It reports the release, {:terminate_child, pid}, as
  # {:release, pid}, and answers it by ending that pid and replying :ok (or
  # {:error, :not_found}); with `release: :silent` it never answers it.
  defp stand_in(test, reply, opts \\ []) do
    release = Keyword.get(opts, :release, :answer)

    pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        Process.put(:"$initial_call", @task_supervisor)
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

  # Waits until `pid` (and any process linked to it other than the caller)
  # is waiting in a receive, or has ended.
  defp settle(pid) do
    {:links, links} = Process.info(pid, :links) || {:links, []}

    if Enum.all?([pid | links -- [self()]], &settled?/1) do
      :ok
    else
      :erlang.yield()
      settle(pid)
    end
  end

  defp settled?(pid), do: Process.info(pid, :status) in [nil, {:status, :waiting}]

  test "D14 fallback: :owner heads and values that do not commit a start run the call once in the plain form; nothing else is called",
       _ctx do
    test = self()
    respond = fn req -> answer(req) end
    dead = spawn(fn -> :ok end)
    _ = down(dead)
    {:ok, agent} = Agent.start(fn -> :ok end)
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    claims =
      owned(
        spawn(fn ->
          Process.put(:"$initial_call", @task_supervisor)
          send(test, :claims_ready)

          receive do
            _ -> exit(:boom)
          end
        end)
      )

    assert_receive :claims_ready, 5_000
    owner = config(respond, @short ++ [call_supervisor: :owner])

    for {ancestors, i} <-
          Enum.with_index([[dead], [agent], [dynamic], [claims], [:a_name], []]) do
      probe(req(owner, "d14-a#{i}"), ancestors)
      {result, _} = probed(5_000)
      assert is_map(result), inspect({ancestors, result})
      assert calls() == 1, inspect(ancestors)
    end

    {:ok, full} = Task.Supervisor.start_link(max_children: 1)
    r = req(owner, "d14-full")
    task = Task.Supervisor.async_nolink(full, fn -> Adapter.send_effect(r) end)
    assert {:ok, result} = Task.yield(task, 5_000)
    assert is_map(result)
    assert calls() == 1

    other = owned(spawn(fn -> Process.sleep(:infinity) end))
    reply_other = stand_in(test, fn _child, _caller -> {:ok, other} end)

    for {v, i} <-
          Enum.with_index([
            dead,
            agent,
            dynamic,
            :d14_unregistered,
            {:via, RaisingVia, :x},
            {:via, ExitingVia, :x},
            reply_other
          ]) do
      probe(req(config(respond, @short ++ [call_supervisor: v]), "d14-v#{i}"))
      {result, _} = probed(@second_bound + @margin)
      assert is_map(result), inspect({v, result})
      assert calls() == 1, inspect(v)
    end

    assert Process.alive?(agent) and Process.alive?(dynamic) and Process.alive?(full)
    assert DynamicSupervisor.which_children(dynamic) == []
    assert Process.alive?(other)
    assert Process.info(other, :message_queue_len) == {:message_queue_len, 0}
    flush_all()
  end

  test "D15 name forms naming a Task.Supervisor make the call process its child",
       _ctx do
    test = self()
    reg = :"d15_reg_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: reg})
    n = System.unique_integer([:positive])
    atom = :"d15_a_#{n}"
    g = {:global, :"d15_g_#{n}"}
    via = {:via, Registry, {reg, :"d15_v_#{n}"}}
    {:ok, by_atom} = Task.Supervisor.start_link(name: atom)
    {:ok, by_global} = Task.Supervisor.start_link(name: g)
    {:ok, by_via} = Task.Supervisor.start_link(name: via)

    for {{name, sup}, i} <-
          Enum.with_index([
            {atom, by_atom},
            {g, by_global},
            {via, by_via},
            {{atom, node()}, by_atom}
          ]) do
      {_sender, call, _guard} = run_outside(held(test, call_supervisor: name), "d15-#{i}")
      assert call in Task.Supervisor.children(sup), inspect(name)
      release(call)
    end

    assert calls() == 4
    flush_all()
  end

  # The provider call reports what it sees of the send task while it runs.
  defp observe(test, then) do
    fn req ->
      [owner | _] = Process.get(:"$callers")
      {:links, owner_links} = Process.info(owner, :links)

      send(
        test,
        {:during, self() in owner_links or guard_of(self()) in owner_links,
         Process.info(owner, :trap_exit)}
      )

      then.(req)
    end
  end

  test "D16 caller invariants on supervised, fallback and default paths for answer, crash, overrun and killed call",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)

    outcomes = [
      {fn req -> answer(req) end, :map},
      {fn _ -> raise "boom" end, {:error, :adapter_error, :ai_embedding}},
      {fn _ ->
         Process.sleep(20_000)
         {:transport, :timeout}
       end, {:error, :timeout, :ai_embedding}},
      {fn _ -> Process.exit(self(), :kill) end, {:error, :adapter_error, :ai_embedding}}
    ]

    for {path, extra} <- [
          supervised: [call_supervisor: sup],
          fallback: [call_supervisor: :owner],
          default: []
        ],
        {{respond, expected}, i} <- Enum.with_index(outcomes) do
      c = config(observe(test, respond), @short ++ extra)
      r = req(c, "d16-#{path}-#{i}")

      if path == :fallback do
        Task.Supervisor.start_child(full, fn ->
          result = Adapter.send_effect(r)

          send(
            test,
            {:probed, result, 0, Process.info(self(), :messages), Process.info(self(), :monitors)}
          )
        end)
      else
        probe(r)
      end

      {result, _} = probed(@second_bound + @margin)
      if expected == :map, do: assert(is_map(result)), else: assert(result == expected)
      assert_receive {:during, linked?, trap}, 1_000
      refute linked?, inspect({path, i})
      assert trap == {:trap_exit, false}
      assert calls() == 1
    end

    flush_all()
  end

  defmodule DecodeProbe do
    # The test provider, with decode/2 reporting the process it runs in.
    alias Elzoo.AiEmbedding.TestProvider
    defdelegate capabilities, to: TestProvider
    defdelegate translate(request, cfg), to: TestProvider
    defdelegate call(wire, opts), to: TestProvider
    defdelegate classify_failure(t), to: TestProvider

    def decode({:probe, pid, exchange}, request) do
      send(pid, {:decoded, self()})
      TestProvider.decode(exchange, request)
    end
  end

  test "D17 decode/2 and the checks run in the send task, not in the call process",
       _ctx do
    test = self()

    {:ok, c} =
      AiEmbedding.configure(
        [
          binding: Elzoo.AiEmbedding.TestBinding,
          tenant: "tenant-a",
          provider: DecodeProbe,
          provider_config: %{
            parent: test,
            respond: fn req ->
              send(test, {:called_in, self()})
              {:ok, {:raw, raw}} = answer(req)
              {:ok, {:probe, test, {:raw, raw}}}
            end
          },
          credentials: fn -> {:ok, @secret} end,
          models: ["test-embed"],
          sink: Sink.to_pid(test)
        ] ++ @short
      )

    r = req(c, "d17")
    sender = spawn(fn -> send(test, {:sent, self(), Adapter.send_effect(r)}) end)
    assert_receive {:sent, ^sender, result}, 5_000
    assert is_map(result), inspect(result)
    assert_received {:called_in, call}
    assert_received {:decoded, ^sender}
    refute call == sender
    flush_all()
  end

  test "D18 a :normal or :boom exit from a third process to the guard does not end a held call, with and without the option",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]), reason <- [:normal, :boom] do
      {_sender, call, guard} = run_outside(held(test, extra), "d18-#{i}-#{reason}")
      third = spawn(fn -> Process.exit(guard, reason) end)
      _ = down(third)
      assert Process.alive?(guard) and Process.alive?(call)
      release(call)
    end

    assert calls() == 4
    flush_all()
  end

  # Turns SASL reports on in Logger's translator for the test's duration and
  # restores the previous filter.
  defp sasl_reports_on do
    %{filters: filters} = :logger.get_primary_config()
    {fun, config} = Keyword.fetch!(filters, :logger_translator)
    :ok = :logger.remove_primary_filter(:logger_translator)
    :ok = :logger.add_primary_filter(:logger_translator, {fun, %{config | sasl: true}})

    on_exit(fn ->
      _ = :logger.remove_primary_filter(:logger_translator)
      :ok = :logger.add_primary_filter(:logger_translator, {fun, config})
    end)
  end

  test "D19 no credential in the logs on the supervised paths, with SASL reports on and shown captured",
       _ctx do
    test = self()
    sasl_reports_on()

    # Positive control: the supervisor report of a killed child of a
    # Task.Supervisor reaches the capture.
    {:ok, s} = Task.Supervisor.start_link()

    control =
      capture_log([level: :debug], fn ->
        {:ok, child} = Task.Supervisor.start_child(s, fn -> Process.sleep(:infinity) end)
        Process.exit(child, :kill)
        _ = down(child)
        _ = Task.Supervisor.children(s)
        Logger.flush()
      end)

    assert control =~ "Child :undefined of Supervisor #{inspect(s)} (Task.Supervisor) terminated",
           control

    assert control =~ "** (exit) killed", control
    Supervisor.stop(s)

    {:ok, sup} = Task.Supervisor.start_link()

    log =
      capture_log([level: :debug], fn ->
        probe(req(config(stall(test), @short ++ [call_supervisor: sup]), "d19-overrun"))
        {result, _} = probed(@second_bound + @margin)
        assert result == {:error, :timeout, :ai_embedding}

        {_sender, call, guard} = run_outside(held(test, [call_supervisor: sup], true), "d19-kill")
        Process.exit(guard, :kill)
        assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000
        _ = down(call)
      end)

    refute log =~ @secret
    flush_all()
  end

  ## Review cases of the shared guard, through the send

  test "D20 abandoned_start_leaves_nothing: non-pid or caller replies and a dying supervisor give the answer with one call",
       _ctx do
    test = self()
    respond = fn req -> answer(req) end

    for {reply, i} <-
          Enum.with_index([
            fn _, _ -> {:ok, nil} end,
            fn _, _ -> {:ok, :undefined} end,
            fn _, caller -> {:ok, caller} end
          ]) do
      sup = stand_in(test, reply)
      probe(req(config(respond, @short ++ [call_supervisor: sup]), "d20-#{i}"))
      {result, _} = probed(1_000 + @second_bound + @margin)
      assert is_map(result), inspect({i, result})
      assert calls() == 1
      assert_receive {:child, child}, 1_000
      # The uncommitted child was released through the stand-in, which lived
      # on through the child's exit.
      assert_received {:release, ^child}
      refute Process.alive?(child)
      assert Process.alive?(sup)
    end

    dying =
      owned(
        spawn(fn ->
          Process.put(:"$initial_call", @task_supervisor)
          send(test, :dying_ready)

          receive do
            {:"$gen_call", _from, {:start_task, args, _, _}} ->
              {:ok, child} = apply(Task.Supervised, :start_link, args)
              settle(child)
              Process.exit(self(), :kill)
          end
        end)
      )

    assert_receive :dying_ready, 5_000
    probe(req(config(respond, @short ++ [call_supervisor: dying]), "d20-dying"))
    {result, _} = probed(1_000 + @second_bound + @margin)
    assert is_map(result)
    assert calls() == 1
    flush_all()
  end

  test "D21 start_reply_names_another_process: plain form makes the one call; the named process gets nothing",
       _ctx do
    test = self()
    other = owned(spawn(fn -> Process.sleep(:infinity) end))
    sup = stand_in(test, fn _child, _caller -> {:ok, other} end)
    probe(req(config(fn req -> answer(req) end, @short ++ [call_supervisor: sup]), "d21"))
    {result, _} = probed(1_000 + @second_bound + @margin)
    assert is_map(result), inspect(result)
    assert calls() == 1
    assert_received {:child, child}
    assert_received {:release, ^child}
    refute Process.alive?(child)
    assert Process.alive?(other)
    assert Process.info(other, :message_queue_len) == {:message_queue_len, 0}
    flush_all()
  end

  test "D22 forged_identification: the forger is not linked, so the plain form makes the one call at once",
       _ctx do
    test = self()

    forger =
      owned(
        spawn(fn ->
          Process.put(:"$initial_call", @task_supervisor)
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
      req(
        config(fn req -> answer(req) end, @start_budget ++ [call_supervisor: forger]),
        "d22"
      )
    )

    {result, elapsed} = probed(4_000 + @second_bound + @margin)
    assert is_map(result), inspect(result)
    assert elapsed < 2_000, inspect(elapsed)
    assert calls() == 1
    flush_all()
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

  test "D23 result_behind_the_stop: an answer after the stop was queued is the result, with and without the option",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]) do
      c =
        config(
          fn req ->
            send(test, {:entered, self(), guard_of(self())})

            receive do
              :go -> answer(req)
            end
          end,
          @short ++ extra
        )

      probe(req(c, "d23-#{i}"))
      assert_receive {:entered, call, guard}, 5_000
      :erlang.suspend_process(guard)
      # The stop from the send task, at the bound.
      await_stop(guard, 1_000 + @margin)
      send(call, :go)
      _ = down(call)
      :erlang.resume_process(guard)
      {result, elapsed} = probed(@second_bound + @margin)
      assert is_map(result), inspect({extra, result})
      assert elapsed <= 1_000 + @second_bound, inspect(elapsed)
    end

    assert calls() == 2
    flush_all()
  end

  test "D24 suspended_guard_is_killed: timeout within the second bound, call and guard dead, with and without the option",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]) do
      c =
        config(
          fn _req ->
            send(test, {:entered, self(), guard_of(self())})

            receive do
              :never -> {:transport, :timeout}
            end
          end,
          @short ++ extra
        )

      probe(req(c, "d24-#{i}"))
      assert_receive {:entered, call, guard}, 5_000
      :erlang.suspend_process(guard)
      {result, elapsed} = probed(1_000 + @second_bound + @margin)
      assert result == {:error, :timeout, :ai_embedding}
      assert elapsed <= 1_000 + @second_bound + @margin, inspect(elapsed)
      refute Process.alive?(call)
      refute Process.alive?(guard)
    end

    assert calls() == 2
    flush_all()
  end

  test "D25 guard_killed_mid_call and guard_killed_in_the_stop_wait: adapter_error within 2,000 ms, call dead",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]),
        phase <- [:mid_call, :stop_wait] do
      c =
        config(
          fn _req ->
            Process.flag(:trap_exit, true)
            send(test, {:entered, self(), guard_of(self())})

            receive do
              :never -> {:transport, :timeout}
            end
          end,
          @short ++ extra
        )

      probe(req(c, "d25-#{i}-#{phase}"))
      assert_receive {:entered, call, guard}, 5_000

      if phase == :stop_wait do
        :erlang.suspend_process(guard)
        await_stop(guard, 1_000 + @margin)
      end

      killed_at = System.monotonic_time(:millisecond)
      Process.exit(guard, :kill)
      {result, _} = probed(2_000)
      assert result == {:error, :adapter_error, :ai_embedding}, inspect({extra, phase})
      assert System.monotonic_time(:millisecond) - killed_at <= 2_000
      refute Process.alive?(call), inspect({extra, phase})
    end

    assert calls() == 4
    flush_all()
  end

  test "D26 unlinked_then_stalls and provider_unlinks_itself: timeout or answer within 2,000 ms, call dead",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    unlink_all = fn ->
      {:links, links} = Process.info(self(), :links)
      Enum.each(links, &Process.unlink/1)
    end

    stalls = fn _req ->
      unlink_all.()
      send(test, {:reported, self()})

      receive do
        :never -> {:transport, :timeout}
      end
    end

    returns = fn req ->
      unlink_all.()
      send(test, {:reported, self()})
      answer(req)
    end

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]),
        {respond, expected} <- [{stalls, :timeout}, {returns, :answer}] do
      probe(req(config(respond, @short ++ extra), "d26-#{i}-#{expected}"))
      {result, elapsed} = probed(2_000 + @margin)
      assert elapsed <= 2_000, inspect(elapsed)
      assert_received {:reported, call}
      refute Process.alive?(call)

      case expected do
        :timeout -> assert result == {:error, :timeout, :ai_embedding}
        :answer -> assert is_map(result), inspect(result)
      end
    end

    assert calls() == 4
    flush_all()
  end

  ## The budget at the start and at the fallback

  defmodule SlowVia do
    # A lookup that takes `ms` before it names `sup`.
    def whereis_name({sup, ms}) do
      Process.sleep(ms)
      sup
    end
  end

  test "D28 a start refused late: the plain run gets only the time left of total_timeout_ms, not a new budget",
       _ctx do
    test = self()
    # The stand-in refuses the start 2,400 ms into the 4,000 ms budget, so the
    # start did not commit and the adapter runs the plain form.
    sup = stand_in(test, fn _child, _caller -> {:delay, 2_400, {:error, :max_children}} end)

    probe(
      req(
        config(stall(test), @start_budget ++ [call_supervisor: sup]),
        "d28"
      )
    )

    {result, elapsed} = probed(4_000 + @second_bound + @margin)
    assert result == {:error, :timeout, :ai_embedding}
    # About 4,000 ms; a full new budget for the plain run would give about
    # 6,400 ms.
    assert elapsed >= 4_000 and elapsed < 5_200, inspect(elapsed)
    assert calls() == 1
    flush_all()
  end

  test "D29 a slow supervisor lookup is inside total_timeout_ms: the call gets only the time left",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    via = {:via, SlowVia, {sup, 2_400}}

    probe(
      req(
        config(stall(test), @start_budget ++ [call_supervisor: via]),
        "d29"
      )
    )

    {result, elapsed} = probed(4_000 + @second_bound + @margin)
    assert result == {:error, :timeout, :ai_embedding}
    assert elapsed >= 4_000 and elapsed < 5_200, inspect(elapsed)
    assert calls() == 1
    assert Task.Supervisor.children(sup) == []
    flush_all()
  end

  test "D30 a start still pending at the bound is a timeout; the late start never invokes the provider",
       _ctx do
    test = self()
    # The stand-in starts the child at once but replies only after the bound.
    sup = stand_in(test, fn child, _caller -> {:delay, 1_500, {:ok, child}} end)

    probe(req(config(fn req -> answer(req) end, @short ++ [call_supervisor: sup]), "d30"))
    {result, elapsed} = probed(1_000 + @second_bound + @margin)
    assert result == {:error, :timeout, :ai_embedding}
    assert elapsed < 1_000 + @margin, inspect(elapsed)
    assert_received {:child, child}
    _ = down(child)
    refute_receive {:call, _, _}, 1_000
    assert calls() == 0
    flush_all()
  end

  test "D31 a release the stand-in never answers: a timeout within the second bound with no provider call",
       _ctx do
    test = self()
    sup = stand_in(test, fn _child, _caller -> {:ok, nil} end, release: :silent)
    probe(req(config(fn req -> answer(req) end, @short ++ [call_supervisor: sup]), "d31"))
    {result, elapsed} = probed(1_000 + @second_bound + @margin)
    # The :not_started comes only after the guard's cleanup bound, past the
    # deadline, so no time is left for the plain run, which never starts it.
    assert result == {:error, :timeout, :ai_embedding}
    assert elapsed <= 1_000 + @second_bound + @margin, inspect(elapsed)
    assert_received {:child, child}
    assert_received {:release, ^child}
    refute Process.alive?(child)
    assert calls() == 0
    flush_all()
  end

  ## A connected remote supervisor

  # A loopback peer node with this build's code paths, the test helper and
  # the remote script loaded; the local node is started with distribution.
  defp peer! do
    unless Node.alive?() do
      _ = System.cmd("epmd", ["-daemon", "-address", "127.0.0.1"])
      name = :"elzoo_ai_embedding_test_#{System.unique_integer([:positive])}@127.0.0.1"

      case Node.start(name, name_domain: :longnames) do
        {:ok, _} -> on_exit(fn -> Node.stop() end)
        other -> flunk("distribution did not start on 127.0.0.1: #{inspect(other)}")
      end
    end

    {:ok, peer, node} =
      :peer.start_link(%{
        name: :"elzoo_ai_embedding_peer_#{System.unique_integer([:positive])}",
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
    helper = Path.expand("../support/ai_embedding_test_helper.exs", __DIR__)
    _ = rpc!(node, Code, :require_file, [helper])
    node
  end

  # Every call to the peer is bounded locally.
  defp rpc!(node, m, f, a), do: :erpc.call(node, m, f, a, 10_000)

  defp remote_sup!(node, name) do
    {pid, _} =
      rpc!(node, Code, :eval_string, [
        "{:ok, p} = Task.Supervisor.start_link(name: #{inspect(name)}); Process.unlink(p); p"
      ])

    pid
  end

  defp remote_config(target) do
    {:ok, c} =
      AiEmbedding.configure(
        [
          binding: Elzoo.AiEmbedding.TestBinding,
          tenant: "tenant-a",
          provider: Elzoo.AiEmbedding.TestProvider,
          provider_config: %{parent: self(), respond: &Elzoo.AiEmbedding.RemoteScript.respond/1},
          credentials: fn -> {:ok, @secret} end,
          models: ["test-embed"],
          sink: Sink.to_pid(self())
        ] ++ @held ++ [call_supervisor: target]
      )

    c
  end

  test "D27 a connected remote Task.Supervisor by name and by pid; an orderly stop ends a trapping call",
       _ctx do
    test = self()
    node = peer!()
    sup = remote_sup!(node, :elzoo_remote_sup)
    :ok = rpc!(node, :persistent_term, :put, [{Elzoo.AiEmbedding.RemoteScript, :test}, test])
    :ok = rpc!(node, :persistent_term, :put, [{Elzoo.AiEmbedding.RemoteScript, :mode}, :answer])

    for {target, i} <- Enum.with_index([{:elzoo_remote_sup, node}, sup]) do
      result = Adapter.send_effect(req(remote_config(target), "d27-#{i}"))
      assert is_map(result), inspect({target, result})
      assert_received {:remote_call, call, ^node}
      refute rpc!(node, Process, :alive?, [call])
    end

    assert calls() == 2

    :ok = rpc!(node, :persistent_term, :put, [{Elzoo.AiEmbedding.RemoteScript, :mode}, :hold])
    r = req(remote_config({:elzoo_remote_sup, node}), "d27-hold")
    spawn(fn -> send(test, {:sent, Adapter.send_effect(r)}) end)
    assert_receive {:remote_call, call, ^node}, 5_000
    assert call in rpc!(node, Task.Supervisor, :children, [:elzoo_remote_sup])
    :ok = rpc!(node, Supervisor, :stop, [:elzoo_remote_sup])
    refute rpc!(node, Process, :alive?, [call])
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000
    assert calls() == 1
    flush_all()
  end
end
