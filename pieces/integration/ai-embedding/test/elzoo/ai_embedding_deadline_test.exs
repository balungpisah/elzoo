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
    assert Conformance.drip_interval_ms() < Conformance.deadline_options()[:receive_timeout_ms]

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

    # The process that ran send_effect/1 keeps no message of the call and its
    # trap-exit flag is restored.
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
      refute Enum.any?(messages, &match?({:EXIT, _, _}, &1)), inspect(messages)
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
          refute Enum.any?(messages, &match?({:EXIT, _, _}, &1)), inspect(messages)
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

  # A call that reports :entered and blocks until :go; for the supervisor tests.
  defp blocking(test) do
    config(fn req ->
      send(test, {:entered, self()})

      receive do
        :go -> answer(req)
      end
    end)
  end

  # Starts send_effect/1 as a task of `sup`, as the EffectIntent owner does, and
  # returns {send task, call process, guard}.
  defp send_under(sup, c, others \\ []) do
    test = self()
    task = Task.Supervisor.async_nolink(sup, fn -> send(test, {:sent, send_effect(c)}) end)
    assert_receive {:entered, call}, 5_000
    # The guard is the one process the send task monitors.
    {:monitors, [{:process, guard}]} = Process.info(task.pid, :monitors)
    _ = others
    {task.pid, call, guard}
  end

  test "D11 invariant: when the Task.Supervisor that owns the send has stopped (Supervisor.stop), the call process is dead; the stop waits for a delayed guard",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    {_send, call, guard} = send_under(sup, blocking(test))

    # Delay the guard's cleanup: suspended, it cannot handle the shutdown.
    :erlang.suspend_process(guard)

    stopper =
      spawn(fn ->
        Process.unlink(sup)
        :ok = Supervisor.stop(sup)
        send(test, {:stopped, Process.alive?(call)})
      end)

    _ = stopper
    # The stop waits for the guard, which waits for the call.
    refute_receive {:stopped, _}, 300
    assert Process.alive?(call)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000
    refute Process.alive?(call)
    drain()
  end

  test "D12 invariant: when the Task.Supervisor that owns the send stops because its parent was killed, the call process is dead by the supervisor's :DOWN",
       _ctx do
    test = self()

    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link()
        send(test, {:sup, sup})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:sup, sup}, 5_000
    {_send, call, guard} = send_under(sup, blocking(test))
    :erlang.suspend_process(guard)
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    refute_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 300
    assert Process.alive?(call)
    :erlang.resume_process(guard)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 5_000
    refute Process.alive?(call)
    drain()
  end

  test "D13 the guard as a child: a normal call leaves no child behind; a killed guard is a crash of this send only and takes no sibling or the supervisor down",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    sibling = Task.Supervisor.async_nolink(sup, fn -> Process.sleep(:infinity) end)

    # A normal call: the result returns and only the sibling stays a child.
    {send_task, call, guard} = send_under(sup, blocking(test), [sibling.pid])
    send(call, :go)
    assert_receive {:sent, envelope}, 5_000
    assert is_map(envelope)
    ref = Process.monitor(send_task)
    assert_receive {:DOWN, ^ref, :process, ^send_task, _}, 5_000
    refute Process.alive?(guard)
    assert Task.Supervisor.children(sup) == [sibling.pid]

    # During a call the guard is a child of the supervisor that owns the send.
    {_send, call, guard} = send_under(sup, blocking(test), [sibling.pid])
    assert guard in Task.Supervisor.children(sup)
    send(call, :go)
    assert_receive {:sent, _}, 5_000
    Process.sleep(50)
    assert Task.Supervisor.children(sup) == [sibling.pid]

    # A guard killed during the call: the send gets adapter_error; the
    # supervisor and the sibling live on and no child is left from the send.
    {send_task, call, guard} = send_under(sup, blocking(test), [sibling.pid])
    call_ref = Process.monitor(call)
    Process.exit(guard, :kill)
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000
    assert_receive {:DOWN, ^call_ref, :process, ^call, _}, 5_000
    ref = Process.monitor(send_task)
    assert_receive {:DOWN, ^ref, :process, ^send_task, _}, 5_000
    assert Process.alive?(sup) and Process.alive?(sibling.pid)
    assert Task.Supervisor.children(sup) == [sibling.pid]
    drain()
  end

  test "D14 fallback: when the head of $ancestors is not a live Task.Supervisor that accepts the child, the guard is started with spawn_monitor and the send completes",
       _ctx do
    test = self()

    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    {:ok, agent} = Agent.start_link(fn -> :ok end)
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    # A Task.Supervisor that refuses the child: its only slot is the sender.
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)

    # A process that claims to be a Task.Supervisor and exits on the call.
    fake =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})

        receive do
          _ -> exit(:boom)
        end
      end)

    c = config(fn req -> answer(req) end)

    run = fn ancestors ->
      spawn(fn ->
        Process.put(:"$ancestors", ancestors)
        send(test, {:fallback, send_effect(c)})
      end)
    end

    for ancestors <- [[dead], [agent], [dynamic], [fake], [:a_name], []] do
      _ = run.(ancestors)
      assert_receive {:fallback, envelope}, 5_000
      assert is_map(envelope), inspect(ancestors)
    end

    # The full supervisor: the send runs as its only child, so start_child is
    # refused ({:error, :max_children}) and the guard is started standalone.
    task = Task.Supervisor.async_nolink(full, fn -> send_effect(c) end)
    assert {:ok, envelope} = Task.yield(task, 5_000)
    assert is_map(envelope)
    assert Process.alive?(full) and Process.alive?(dynamic) and Process.alive?(agent)
    assert DynamicSupervisor.which_children(dynamic) == []
    flush_all()
  end
end
