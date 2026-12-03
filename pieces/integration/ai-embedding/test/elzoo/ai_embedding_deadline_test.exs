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

  # ---- call_supervisor -------------------------------------------------

  # The invariant tests use a total bound no case reaches.
  @held [receive_timeout_ms: 1_000, total_timeout_ms: 60_000]

  # A call that reports {:entered, itself, its guard} (its only link) and
  # blocks until :go. With `trap` it traps exits, so only a kill ends it.
  defp held(test, extra, trap \\ false) do
    config(
      fn req ->
        if trap, do: Process.flag(:trap_exit, true)
        {:links, [guard]} = Process.info(self(), :links)
        send(test, {:entered, self(), guard})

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

  # A guard started under `sup` is its child; a plain guard is linked to its
  # call process only.
  defp supervised?(guard, sup), do: guard in Task.Supervisor.children(sup)
  defp plain?(guard, call), do: Process.info(guard, :links) == {:links, [call]}

  defp release(call) do
    send(call, :go)
    assert_receive {:sent, result}, 5_000
    assert is_map(result), inspect(result)
  end

  test "D11 default: the guard takes no slot of the Task.Supervisor that runs the send",
       _ctx do
    test = self()
    c = held(test, [])
    {:ok, sup} = Task.Supervisor.start_link(max_children: 2)
    {_task, call, guard} = run_under(sup, c, "d11")
    refute supervised?(guard, sup)
    assert plain?(guard, call)
    second = Task.Supervisor.async_nolink(sup, fn -> :second end)
    assert {:ok, :second} = Task.yield(second, 5_000)
    release(call)
    assert calls() == 1
    flush_all()
  end

  test "D12 invariant, :owner: with the send a task of sup, Supervisor.stop of sup, or its parent killed, ends only after the trapping call has ended",
       _ctx do
    test = self()
    c = held(test, [call_supervisor: :owner], true)

    # Supervisor.stop
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    {task, call, guard} = run_under(sup, c, "d12-stop")
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    stop_async(sup, call)
    _ = down(task)
    refute_receive {:stopped, _}, 300
    assert Process.alive?(call)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000

    # The parent killed
    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link()
        send(test, {:sup, sup})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:sup, sup}, 5_000
    {task, call, guard} = run_under(sup, c, "d12-parent")
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    _ = down(task)
    refute_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 300
    assert Process.alive?(call)
    :erlang.resume_process(guard)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 5_000
    refute Process.alive?(call)
    assert calls() == 2
    flush_all()
  end

  test "D13 invariant, a named supervisor: with the send outside sup and call_supervisor: sup, Supervisor.stop of sup, or its parent killed, ends only after the trapping call has ended; the send gets adapter_error",
       _ctx do
    test = self()

    # Supervisor.stop: the guard ends with :shutdown once the call is dead.
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    c = held(test, [call_supervisor: sup], true)
    {sender, call, guard} = run_outside(c, "d13-stop")
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    guard_ref = Process.monitor(guard)
    stop_async(sup, call)
    refute_receive {:stopped, _}, 300
    assert Process.alive?(call) and Process.alive?(sender)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000
    assert_receive {:DOWN, ^guard_ref, :process, ^guard, :shutdown}, 5_000
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000

    # The parent killed
    parent =
      spawn(fn ->
        {:ok, sup} = Task.Supervisor.start_link()
        send(test, {:sup, sup})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:sup, sup}, 5_000
    c = held(test, [call_supervisor: sup], true)
    {_sender, call, guard} = run_outside(c, "d13-parent")
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    sup_ref = Process.monitor(sup)
    Process.exit(parent, :kill)
    refute_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 300
    assert Process.alive?(call)
    :erlang.resume_process(guard)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 5_000
    refute Process.alive?(call)
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000
    assert calls() == 2
    flush_all()
  end

  test "D14 guard shutdown: under a Task.Supervisor started with the deprecated shutdown: :brutal_kill, the stop still waits for the trapping call",
       _ctx do
    test = self()

    {{:ok, sup}, _} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Task.Supervisor.start_link(shutdown: :brutal_kill)
      end)

    Process.unlink(sup)
    c = held(test, [call_supervisor: sup], true)
    {_sender, call, guard} = run_outside(c, "d14")
    assert supervised?(guard, sup)
    :erlang.suspend_process(guard)
    stop_async(sup, call)
    refute_receive {:stopped, _}, 300
    assert Process.alive?(call)
    :erlang.resume_process(guard)
    assert_receive {:stopped, false}, 5_000
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000
    flush_all()
  end

  test "D15 the guard as a child: during a call it is a child of the named supervisor; a normal call leaves no child behind; a killed guard is a crash of that send only and takes no sibling or the supervisor down",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    c = held(test, call_supervisor: :owner)
    {:ok, sibling} = Task.Supervisor.start_child(sup, fn -> Process.sleep(:infinity) end)

    {task, call, guard} = run_under(sup, c, "d15-normal")
    assert supervised?(guard, sup)
    release(call)
    _ = down(task)
    _ = down(guard)
    assert Task.Supervisor.children(sup) == [sibling]

    {task, call, guard} = run_under(sup, c, "d15-killed")
    Process.exit(guard, :kill)
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000
    _ = down(call)
    _ = down(task)
    assert Task.Supervisor.children(sup) == [sibling]
    assert Process.alive?(sup) and Process.alive?(sibling)
    assert calls() == 2
    flush_all()
  end

  test "D16 fallback: a value that does not name a live Task.Supervisor that accepts the child starts the guard with spawn_monitor; the send completes; nothing else is called",
       _ctx do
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
    owned(claims)

    # :owner, by the head of the send task's $ancestors.
    owner = held(test, call_supervisor: :owner)

    for {ancestors, i} <-
          Enum.with_index([[dead], [agent], [dynamic], [claims], [:a_name], []]) do
      {_sender, call, guard} = run_outside(owner, "d16-#{i}", ancestors)
      assert plain?(guard, call), inspect(ancestors)
      release(call)
    end

    # A Task.Supervisor at max_children: the send task is its only child.
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)
    {_task, call, guard} = run_under(full, owner, "d16-full")
    assert plain?(guard, call)
    release(call)

    # The value given directly.
    for {v, i} <- Enum.with_index([dead, agent, dynamic, :d16_unregistered]) do
      c = held(test, call_supervisor: v)
      {_sender, call, guard} = run_outside(c, "d16-v#{i}")
      assert plain?(guard, call), inspect(v)
      release(call)
    end

    assert Process.alive?(agent) and Process.alive?(dynamic) and Process.alive?(full)
    assert DynamicSupervisor.which_children(dynamic) == []
    assert calls() == 11
    flush_all()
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

  test "D17 name forms: an atom, {:global, n}, {:via, mod, n} and {name, node()} naming a Task.Supervisor make the guard its child; naming an Agent or nothing starts it with spawn_monitor",
       _ctx do
    test = self()
    reg = :"d17_reg_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: reg})

    forms = fn tag ->
      atom = :"d17_#{tag}_#{System.unique_integer([:positive])}"
      g = {:global, atom}
      via = {:via, Registry, {reg, atom}}
      {[atom, g, via, {atom, node()}], [name: atom], [name: g], [name: via]}
    end

    {names, a, b, d} = forms.(:sup)

    sups =
      for opts <- [a, b, d] do
        {:ok, pid} = Task.Supervisor.start_link(opts)
        pid
      end

    for {{name, sup}, i} <- Enum.with_index(Enum.zip(names, sups ++ [hd(sups)])) do
      c = held(test, call_supervisor: name)
      {_sender, call, guard} = run_outside(c, "d17-s#{i}")
      assert supervised?(guard, sup), inspect(name)
      release(call)
    end

    {names, a, b, d} = forms.(:agent)

    agents =
      for opts <- [a, b, d] do
        {:ok, pid} = Agent.start(fn -> :ok end, opts)
        pid
      end

    {nothing, _, _, _} = forms.(:none)

    for {name, i} <- Enum.with_index(names ++ nothing ++ [{:via, RaisingVia, :x}]) do
      c = held(test, call_supervisor: name)
      {_sender, call, guard} = run_outside(c, "d17-f#{i}")
      assert plain?(guard, call), inspect(name)
      release(call)
    end

    assert Enum.all?(agents, &Process.alive?/1)
    assert calls() == 13
    flush_all()
  end

  test "D18 check, then call: start_child goes to the pid resolved and checked, never to the name again",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    {:ok, agent} = Agent.start(fn -> :ok end)
    counter = :counters.new(1, [])
    c = held(test, call_supervisor: {:via, FlipVia, {counter, sup, agent}})
    {_sender, call, guard} = run_outside(c, "d18")
    assert supervised?(guard, sup)
    assert :counters.get(counter, 1) == 1
    release(call)
    assert Process.alive?(agent)
    assert Process.info(agent, :message_queue_len) == {:message_queue_len, 0}
    flush_all()
  end

  # Claims to be a Task.Supervisor, starts the child as a Task.Supervisor
  # would, lets it settle, then is killed before it replies: the start's
  # outcome is unknown to the send task.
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
    owned(fake)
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

  test "D19 single start: a start whose outcome is unknown never runs call/2; the fallback guard makes the only call",
       _ctx do
    test = self()
    fake = dying_supervisor(test)
    c = config(fn req -> answer(req) end, @held ++ [call_supervisor: fake])
    assert is_map(Adapter.send_effect(req(c, "d19")))
    assert_receive {:first_guard, first}, 5_000
    assert down(first) in [:shutdown, :noproc]
    refute Process.alive?(fake)
    assert calls() == 1
    flush_all()
  end

  # In the send task: one send, then its messages and monitors. During the
  # call, the call reports whether its guard is linked to the send task and
  # what the send task monitors.
  defp probe(r, test) do
    result = Adapter.send_effect(r)
    send(test, {:after, result, Process.info(self(), :messages), Process.info(self(), :monitors)})
  end

  defp observe(test) do
    fn req ->
      [owner | _] = Process.get(:"$callers")
      {:links, [guard]} = Process.info(self(), :links)
      {:links, owner_links} = Process.info(owner, :links)
      {:monitors, monitors} = Process.info(owner, :monitors)
      # The send task monitors exactly the guard and this call process.
      watched = Enum.sort(monitors) == Enum.sort([{:process, guard}, {:process, self()}])
      send(test, {:during, guard in owner_links, watched})
      answer(req)
    end
  end

  defp assert_clean(path) do
    assert_receive {:during, linked?, monitored?}, 5_000
    refute linked?, inspect(path)
    assert monitored?, inspect(path)
    assert_receive {:after, result, messages, monitors}, 5_000
    assert is_map(result), inspect({path, result})
    assert messages == {:messages, []}, inspect({path, messages})
    assert monitors == {:monitors, []}, inspect({path, monitors})
    assert calls() == 1
  end

  test "D20 caller invariants on both paths: the send task keeps no message or monitor of the call; the guard is not linked to it",
       _ctx do
    test = self()

    # Supervised: the send a task of sup with call_supervisor: :owner.
    {:ok, sup} = Task.Supervisor.start_link()
    r = req(config(observe(test), @held ++ [call_supervisor: :owner]), "d20-s")
    Task.Supervisor.start_child(sup, fn -> probe(r, test) end)
    assert_clean(:supervised)

    # Fallback: a Task.Supervisor at max_children, the send task its only child.
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)
    r = req(config(observe(test), @held ++ [call_supervisor: :owner]), "d20-f")
    Task.Supervisor.start_child(full, fn -> probe(r, test) end)
    assert_clean(:fallback)

    # The default.
    r = req(config(observe(test), @held), "d20-d")
    spawn(fn -> probe(r, test) end)
    assert_clean(:default)
    flush_all()
  end

  test "D21 an exit signal (:normal or :boom) from a process other than the guard's supervisor does not end the call, with and without the option",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]), reason <- [:normal, :boom] do
      c = held(test, extra)
      {_sender, call, guard} = run_outside(c, "d21-#{i}-#{reason}")
      :erlang.suspend_process(guard)

      other =
        spawn(fn ->
          Process.exit(guard, reason)
          send(call, :go)
        end)

      _ = down(other)
      _ = down(call)
      :erlang.resume_process(guard)
      assert_receive {:sent, result}, 5_000
      assert is_map(result), inspect({extra, reason, result})
    end

    assert calls() == 4
    flush_all()
  end

  # A pid of another node, made without distribution (NEW_PID_EXT).
  defp remote_pid do
    node = "elzoo_remote@nohost"
    :erlang.binary_to_term(<<131, 88, 119, byte_size(node), node::binary, 1::32, 0::32, 1::32>>)
  end

  test "D22 :owner with the head of $ancestors on another node takes the fallback without calling it; a remote pid given directly is called as given",
       _ctx do
    test = self()
    remote = remote_pid()
    refute node(remote) == node()
    :erlang.trace_pattern({Task.Supervisor, :start_child, 3}, true, [:local])

    try do
      for {{value, ancestors, called?}, i} <-
            Enum.with_index([{:owner, [remote], false}, {remote, nil, true}]) do
        r = req(config(fn req -> answer(req) end, @held ++ [call_supervisor: value]), "d22-#{i}")

        sender =
          spawn(fn ->
            if ancestors, do: Process.put(:"$ancestors", ancestors)

            receive do
              :go -> send(test, {:sent, Adapter.send_effect(r)})
            end
          end)

        :erlang.trace(sender, true, [:call])
        send(sender, :go)
        assert_receive {:sent, result}, 5_000
        assert is_map(result), inspect(result)

        called =
          receive do
            {:trace, ^sender, :call, {Task.Supervisor, :start_child, [^remote | _]}} -> true
          after
            100 -> false
          end

        assert called == called?, inspect(value)
      end
    after
      :erlang.trace_pattern({Task.Supervisor, :start_child, 3}, false, [:local])
    end

    assert calls() == 2
    flush_all()
  end

  test "D23 no credential in the logs on the paths that can log: the overrun through the owner, a refused supervisor start, a killed supervised guard, a provider failure carrying the credential",
       ctx do
    test = self()

    log =
      capture_log([level: :debug], fn ->
        # The overrun through the EffectIntent owner.
        {delivery, _, _} = dispatch(config(stall(test)), ctx, "d23-overrun")
        assert {:outcome, _, {:unknown, :timeout}} = delivery

        # A Task.Supervisor at max_children refuses the guard: the fallback.
        {:ok, full} = Task.Supervisor.start_link(max_children: 1)
        r = req(config(fn req -> answer(req) end, @held ++ [call_supervisor: :owner]), "d23-full")
        task = Task.Supervisor.async_nolink(full, fn -> Adapter.send_effect(r) end)
        assert {:ok, result} = Task.yield(task, 5_000)
        assert is_map(result)

        # A supervised guard killed mid-call.
        {:ok, sup} = Task.Supervisor.start_link()
        k = held(test, call_supervisor: sup)
        {_sender, _call, guard} = run_outside(k, "d23-kill")
        Process.exit(guard, :kill)
        assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000

        # A provider failure whose meta carries the credential.
        f = config(fn _req -> {:ok, {:status, :provider_error, %{body: @secret}}} end, @held)
        assert {:error, _, :ai_embedding} = Adapter.send_effect(req(f, "d23-fail"))
      end)

    refute log =~ @secret
    flush_all()
  end

  test "D24 after the stop: a result or a crash report already in the mailbox is taken; nothing is an overrun; a message of another call is left alone",
       _ctx do
    ref = make_ref()
    other = make_ref()

    send(self(), {ref, {:returned, {:ok, :exchange}}})
    assert Adapter.after_stop(ref) == {:returned, {:ok, :exchange}}

    send(self(), {ref, :crashed})
    assert Adapter.after_stop(ref) == :crashed

    assert Adapter.after_stop(ref) == :overrun

    send(self(), {other, {:returned, :late}})
    assert Adapter.after_stop(ref) == :overrun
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
    owned(pid)
  end

  test "D25 a start_child reply that is not {:ok, pid} of another process starts the guard with spawn_monitor and the send completes",
       _ctx do
    test = self()

    for {reply, i} <-
          Enum.with_index([
            fn _ -> {:ok, :undefined} end,
            fn _ -> {:ok, nil} end,
            fn caller -> {:ok, caller} end
          ]) do
      liar = lying_supervisor(test, reply)
      c = held(test, call_supervisor: liar)
      {_sender, call, guard} = run_outside(c, "d25-#{i}")
      assert plain?(guard, call)
      release(call)
    end

    assert calls() == 3
    flush_all()
  end

  ## Issue #1340 and the second review of pull request 1184

  @short [receive_timeout_ms: 1_000, total_timeout_ms: 1_000]

  # Claims to be a Task.Supervisor, starts the real guard as a Task.Supervisor
  # would, reports it, then answers with `reply.(guard)` (or never, for
  # `:hold`).
  defp stand_in(test, reply) do
    pid =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :stand_in_ready)

        receive do
          {:"$gen_call", {caller, _} = from, {:start_task, args, _, _}} ->
            {:ok, guard} = apply(Task.Supervised, :start_link, args)
            # The guard has sent its ready before any reply.
            settle(guard)
            send(test, {:real_guard, guard})

            case reply.(guard, caller) do
              :hold -> :ok
              answer -> GenServer.reply(from, answer)
            end

            Process.sleep(:infinity)
        end
      end)

    assert_receive :stand_in_ready, 5_000
    owned(pid)
  end

  # A process the test spawned that would otherwise outlive it.
  defp owned(pid) do
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp bounded_send(r, ms) do
    task = Task.async(fn -> Adapter.send_effect(r) end)
    Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) || :no_return
  end

  test "D26 a start reply naming an unrelated live process: the start does not commit, the fallback makes the only call, the named process gets nothing (#1340 case 1)",
       _ctx do
    test = self()
    other = owned(spawn(fn -> Process.sleep(:infinity) end))
    sup = stand_in(test, fn _guard, _caller -> {:ok, other} end)
    # total_timeout_ms 300: the start (its identification bound) and the call
    # each stay within it.
    c =
      config(fn req -> answer(req) end,
        receive_timeout_ms: 1_000,
        total_timeout_ms: 300,
        call_supervisor: sup
      )

    sender =
      Task.async(fn ->
        result = Adapter.send_effect(req(c, "d26"))
        {result, Process.info(self(), :messages), Process.info(self(), :monitors)}
      end)

    assert {:ok, {result, messages, monitors}} = Task.yield(sender, 600)
    assert is_map(result), inspect(result)
    assert messages == {:messages, []}
    assert monitors == {:monitors, []}
    assert calls() == 1
    assert_receive {:real_guard, guard}, 5_000
    # The real guard identified itself, got no go, and was told to stop.
    assert_receive_down(guard, 1_000, :normal)
    assert Process.alive?(other)
    assert Process.info(other, :message_queue_len) == {:message_queue_len, 0}
    flush_all()
  end

  # `:noproc`: the process had already ended when the monitor was set.
  defp assert_receive_down(pid, ms, reason) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, got}, ms
    assert got in [reason, :noproc], inspect(got)
  end

  test "D27 a provider call that unlinks itself from the guard and returns: the send completes, with and without the option (#1340 case 2)",
       _ctx do
    {:ok, sup} = Task.Supervisor.start_link()

    unlinking = fn req ->
      {:links, links} = Process.info(self(), :links)
      Enum.each(links, &Process.unlink/1)
      answer(req)
    end

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]) do
      c = config(unlinking, @short ++ extra)
      assert {:ok, result} = bounded_send(req(c, "d27-#{i}"), 2_000)
      assert is_map(result), inspect({extra, result})
    end

    assert calls() == 2
    flush_all()
  end

  test "D28 a result or crash report the guard holds when the bound runs out is taken, not an overrun (the production wiring of after_stop/1)",
       _ctx do
    test = self()

    for {outcome, i} <- Enum.with_index([:answer, :raise]) do
      c =
        config(
          fn req ->
            {:links, [guard]} = Process.info(self(), :links)
            send(test, {:entered, self(), guard})

            receive do
              :go -> if outcome == :raise, do: raise("late #{@secret}"), else: answer(req)
            end
          end,
          receive_timeout_ms: 1_000,
          total_timeout_ms: 1_000
        )

      {_sender, call, guard} = run_outside(c, "d28-#{i}")
      :erlang.suspend_process(guard)
      send(call, :go)
      _ = down(call)
      # The guard holds the result, the call's :DOWN and :EXIT; at the bound the
      # send task adds the stop. Only then is the guard resumed.
      await_queue(guard, 4)
      :erlang.resume_process(guard)
      assert_receive {:sent, result}, 5_000

      case outcome do
        :answer -> assert is_map(result), inspect(result)
        :raise -> assert result == {:error, :adapter_error, :ai_embedding}
      end
    end

    assert calls() == 2
    flush_all()
  end

  defp await_queue(pid, n) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len >= n ->
        :ok

      _ ->
        Process.sleep(10)
        await_queue(pid, n)
    end
  end

  defmodule ExitingVia do
    def whereis_name(_), do: exit(:lookup)
  end

  test "D29 start edges: a lookup that exits falls back; a pending start whose send task dies never runs call/2; a start that is refused after the guard was spawned leaves that guard to end after 5,000 ms without a call",
       _ctx do
    test = self()

    # A {:via, mod, n} lookup that exits takes the fallback.
    c = held(test, call_supervisor: {:via, ExitingVia, :x})
    {_sender, call, guard} = run_outside(c, "d29-via")
    assert plain?(guard, call)
    release(call)
    assert calls() == 1

    # The send task dies while its start is pending: the guard ends at once.
    sup = stand_in(test, fn _guard, _caller -> :hold end)
    c = config(fn req -> answer(req) end, @short ++ [call_supervisor: sup])
    r = req(c, "d29-pending")
    sender = spawn(fn -> Adapter.send_effect(r) end)
    assert_receive {:real_guard, guard}, 5_000
    guard_ref = Process.monitor(guard)
    Process.exit(sender, :kill)
    assert_receive {:DOWN, ^guard_ref, :process, ^guard, :normal}, 1_000
    assert calls() == 0

    # The start is refused after the guard was spawned: the fallback guard
    # makes the only call; the first guard never gets its go and ends.
    sup = stand_in(test, fn _guard, _caller -> {:error, :refused} end)
    c = config(fn req -> answer(req) end, @short ++ [call_supervisor: sup])
    assert {:ok, result} = bounded_send(req(c, "d29-refused"), 2_000)
    assert is_map(result)
    assert_receive {:real_guard, guard}, 5_000
    assert_receive_down(guard, 6_000, :normal)
    assert calls() == 1
    flush_all()
  end

  ## Second round of reviews of pull request 1184

  test "D30 a stop queued ahead of the call's result: the guard still forwards the result it finds after the kill (result-first and stop-first orders)",
       _ctx do
    test = self()

    c =
      config(
        fn req ->
          {:links, [guard]} = Process.info(self(), :links)
          send(test, {:entered, self(), guard})

          receive do
            :go -> answer(req)
          end
        end,
        receive_timeout_ms: 1_000,
        total_timeout_ms: 1_000
      )

    {_sender, call, guard} = run_outside(c, "d30")
    :erlang.suspend_process(guard)
    # At the bound the send task queues the stop; only then does the call
    # answer, so its result lands behind the stop.
    await_queue(guard, 1)
    send(call, :go)
    _ = down(call)
    :erlang.resume_process(guard)
    assert_receive {:sent, result}, 5_000
    assert is_map(result), inspect(result)
    assert calls() == 1
    flush_all()
  end

  test "D31 a guard that is started but never committed ends after the 5,000 ms go wait, while its send task lives on, without a call",
       _ctx do
    test = self()
    # The start never answers: the send task waits in start_child, alive, and
    # sends no go and no stop.
    sup = stand_in(test, fn _guard, _caller -> :hold end)
    c = config(fn req -> answer(req) end, @short ++ [call_supervisor: sup])
    r = req(c, "d31")
    sender = owned(spawn(fn -> send(test, {:sent, Adapter.send_effect(r)}) end))
    assert_receive {:real_guard, guard}, 5_000
    started = System.monotonic_time(:millisecond)
    guard_ref = Process.monitor(guard)
    refute_receive {:DOWN, ^guard_ref, :process, ^guard, _}, 4_000
    assert_receive {:DOWN, ^guard_ref, :process, ^guard, :normal}, 2_500
    assert System.monotonic_time(:millisecond) - started >= 4_000
    assert Process.alive?(sender)
    refute_received {:sent, _}
    assert calls() == 0
    flush_all()
  end

  test "D32 the kit's deadline constants are exactly 1,000, 2,000, 250 and a 3,000 ms limit; the stop wait is 5,000 ms" do
    assert Conformance.deadline_options() == [receive_timeout_ms: 1_000, total_timeout_ms: 2_000]
    assert Conformance.drip_interval_ms() == 250
    assert Adapter.stop_wait_ms() == 5_000
    assert Adapter.kill_wait_ms() == 1_000
    [%{id: id}] = Conformance.deadline_scenarios()
    good = {:outcome, "a", {:unknown, :timeout}}

    assert :ok ==
             Conformance.check_deadline(id, good, 1, %{elapsed_ms: 3_000, exchange_stopped: true})

    assert {:error, ^id, :elapsed} =
             Conformance.check_deadline(id, good, 1, %{elapsed_ms: 3_001, exchange_stopped: true})
  end

  test "D33 after a failed call the send task keeps no message or monitor: a killed supervised guard, a crash on the fallback path, an overrun",
       _ctx do
    test = self()

    probe = fn r ->
      result = Adapter.send_effect(r)
      send(test, {:after, result, Process.info(self(), :messages), Process.info(self(), :monitors)})
    end

    # A supervised guard killed mid-call.
    {:ok, sup} = Task.Supervisor.start_link()
    r = req(held(test, call_supervisor: sup), "d33-kill")
    spawn(fn -> probe.(r) end)
    assert_receive {:entered, _call, guard}, 5_000
    Process.exit(guard, :kill)
    assert_receive {:after, {:error, :adapter_error, :ai_embedding}, msgs, mons}, 5_000
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}

    # The fallback path (a Task.Supervisor at max_children): the call raises.
    {:ok, full} = Task.Supervisor.start_link(max_children: 1)
    raising = config(fn _ -> raise "boom" end, @short ++ [call_supervisor: :owner])
    r = req(raising, "d33-raise")
    Task.Supervisor.start_child(full, fn -> probe.(r) end)
    assert_receive {:after, {:error, :adapter_error, :ai_embedding}, msgs, mons}, 5_000
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}

    # An overrun, with the option.
    r = req(config(stall(test), @short ++ [call_supervisor: sup]), "d33-overrun")
    spawn(fn -> probe.(r) end)
    assert_receive {:after, {:error, :timeout, :ai_embedding}, msgs, mons}, 5_000
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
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

  test "D34 decode/2 and the interface's checks run in the send task, not in the call process",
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

    r = req(c, "d34")
    sender = spawn(fn -> send(test, {:sent, self(), Adapter.send_effect(r)}) end)
    assert_receive {:sent, ^sender, result}, 5_000
    assert is_map(result), inspect(result)
    assert_received {:called_in, call}
    assert_received {:decoded, ^sender}
    refute call == sender
    flush_all()
  end

  ## Third round of reviews of pull request 1184

  test "D35 an abandoned start leaves no message in the send task, and the guard it started is told to stop: replies {:ok, nil}, {:ok, :undefined}, {:ok, caller}, {:error, :refused}, and a supervisor that dies mid-start",
       _ctx do
    test = self()

    after_send = fn r ->
      fn ->
        result = Adapter.send_effect(r)
        # A message sent to the removed alias later is dropped, not delivered.
        Process.sleep(100)

        send(
          test,
          {:after, result, Process.info(self(), :messages), Process.info(self(), :monitors)}
        )
      end
    end

    replies = [
      fn _guard, _caller -> {:ok, nil} end,
      fn _guard, _caller -> {:ok, :undefined} end,
      fn _guard, caller -> {:ok, caller} end,
      fn _guard, _caller -> {:error, :refused} end
    ]

    for {reply, i} <- Enum.with_index(replies) do
      sup = stand_in(test, reply)
      c = config(fn req -> answer(req) end, @short ++ [call_supervisor: sup])
      spawn(after_send.(req(c, "d35-#{i}")))
      assert_receive {:real_guard, guard}, 5_000
      assert_receive {:after, result, msgs, mons}, 5_000
      assert is_map(result), inspect({i, result})
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}, inspect(i)
      assert_receive_down(guard, 1_000, :normal)
    end

    # The supervisor is killed after its child sent the ready, before it
    # replies.
    fake = dying_supervisor(test)
    c = config(fn req -> answer(req) end, @short ++ [call_supervisor: fake])
    spawn(after_send.(req(c, "d35-dying")))
    assert_receive {:first_guard, _}, 5_000
    assert_receive {:after, result, msgs, mons}, 5_000
    assert is_map(result)
    assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
    assert calls() == 5
    flush_all()
  end

  # A hostile stand-in: it reads the alias from the guard function it is
  # given, forges the guard's identification with its own pid, answers as
  # itself, and records what it receives.
  defp forging_supervisor(test, forge_result) do
    pid =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :forger_ready)

        receive do
          {:"$gen_call", from,
           {:start_task, [_owner, _callers, {:erlang, :apply, [fun, []]}], _, _}} ->
            {:env, env} = :erlang.fun_info(fun, :env)
            ref = Enum.find(env, &is_reference/1)
            send(ref, {ref, :ready, self()})
            GenServer.reply(from, {:ok, self()})
            forger_loop(test, forge_result)
        end
      end)

    assert_receive :forger_ready, 5_000
    owned(pid)
  end

  # With `forge_result` set to `:go` or `:stop`, the forger answers that
  # message with a well-formed result of its own.
  defp forger_loop(test, forge_result) do
    receive do
      m ->
        send(test, {:forger_got, m})

        case m do
          {ref, tag} when tag == forge_result ->
            items = for i <- 0..2, do: %{index: i, vector: unit(i)}
            send(ref, {ref, {:returned, {:ok, {:raw, TestHelper.raw(items)}}}})

          _ ->
            :ok
        end

        forger_loop(test, forge_result)
    end
  end

  test "D36 a forged identification commits the start to a process that is not the guard: the send ends within the call bound plus the stop and kill waits, with no call, a clean mailbox and the forger killed; a forged result is returned",
       _ctx do
    test = self()

    for forge_result <- [false, :go, :stop] do
      forger = forging_supervisor(test, forge_result)

      c =
        config(fn req -> answer(req) end,
          receive_timeout_ms: 1_000,
          total_timeout_ms: 300,
          call_supervisor: forger
        )

      r = req(c, "d36-#{forge_result}")
      started = System.monotonic_time(:millisecond)

      sender =
        Task.async(fn ->
          result = Adapter.send_effect(r)
          {result, Process.info(self(), :messages), Process.info(self(), :monitors)}
        end)

      limit = 2 * 300 + Adapter.stop_wait_ms() + Adapter.kill_wait_ms() + 1_000
      assert {:ok, {result, msgs, mons}} = Task.yield(sender, limit)
      elapsed = System.monotonic_time(:millisecond) - started

      # A result sent on the go, or after the stop and before the stop wait
      # ends, is in the mailbox when the send returns: it is returned.
      if forge_result,
        do: assert(is_map(result), inspect({forge_result, result})),
        else: assert(result == {:error, :timeout, :ai_embedding})

      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert elapsed >= Adapter.stop_wait_ms(), inspect(elapsed)
      assert_received {:forger_got, {_, :go}}
      # Past the stop wait the forger, taken for the guard, was killed.
      refute Process.alive?(forger)
    end

    assert calls() == 0
    flush_all()
  end

  test "D38 a real guard that does not end within the stop wait: the send kills it and the live provider call before it returns timeout",
       _ctx do
    test = self()

    c =
      config(
        fn req ->
          {:links, [guard]} = Process.info(self(), :links)
          send(test, {:entered, self(), guard})

          receive do
            :go -> answer(req)
          end
        end,
        receive_timeout_ms: 1_000,
        total_timeout_ms: 300
      )

    {sender, call, guard} = run_outside(c, "d38")
    :erlang.suspend_process(guard)
    limit = 300 + Adapter.stop_wait_ms() + Adapter.kill_wait_ms() + 1_000
    assert_receive {:sent, {:error, :timeout, :ai_embedding}}, limit
    refute Process.alive?(call)
    refute Process.alive?(guard)
    _ = sender
    assert calls() == 1
    flush_all()
  end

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

  test "D37 a connected remote Task.Supervisor, by registered name and by pid: the guard and the call run on that node as its child, the result comes back, and an orderly stop of it ends a trapping call before it returns",
       _ctx do
    test = self()
    node = peer!()
    sup = remote_sup!(node, :elzoo_remote_sup)
    :ok = rpc!(node, :persistent_term, :put, [{Elzoo.AiEmbedding.RemoteScript, :test}, test])

    # The answer, by {name, node} and by pid.
    :ok =
      rpc!(node, :persistent_term, :put, [{Elzoo.AiEmbedding.RemoteScript, :mode}, :answer])

    for {target, i} <- Enum.with_index([{:elzoo_remote_sup, node}, sup]) do
      result = Adapter.send_effect(req(remote_config(target), "d37-#{i}"))
      assert is_map(result), inspect({target, result})
      assert_received {:remote_call, call, ^node}
      refute rpc!(node, Process, :alive?, [call])
    end

    assert calls() == 2

    # A trapping call held on the peer: the guard is the remote supervisor's
    # child, and Supervisor.stop of it returns only after the call has ended.
    :ok = rpc!(node, :persistent_term, :put, [{Elzoo.AiEmbedding.RemoteScript, :mode}, :hold])
    r = req(remote_config({:elzoo_remote_sup, node}), "d37-hold")
    spawn(fn -> send(test, {:sent, Adapter.send_effect(r)}) end)
    assert_receive {:remote_call, call, ^node}, 5_000
    {:links, [guard]} = rpc!(node, Process, :info, [call, :links])
    assert guard in rpc!(node, Task.Supervisor, :children, [:elzoo_remote_sup])
    :ok = rpc!(node, Supervisor, :stop, [:elzoo_remote_sup])
    refute rpc!(node, Process, :alive?, [call])
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 5_000
    assert calls() == 1
    flush_all()
  end

  test "D39 the call runs only after its pid was reported: a provider that suspends its guard first and traps exits is still killed when the stop wait expires",
       _ctx do
    test = self()

    c =
      config(
        fn _req ->
          {:links, [guard]} = Process.info(self(), :links)
          :erlang.suspend_process(guard)
          Process.flag(:trap_exit, true)
          Process.unlink(guard)
          send(test, {:entered, self(), guard})

          receive do
            :never -> {:transport, :timeout}
          end
        end,
        receive_timeout_ms: 1_000,
        total_timeout_ms: 300
      )

    {_sender, call, guard} = run_outside(c, "d39")
    limit = 300 + Adapter.stop_wait_ms() + Adapter.kill_wait_ms() + 1_000
    assert_receive {:sent, {:error, :timeout, :ai_embedding}}, limit
    refute Process.alive?(call)
    refute Process.alive?(guard)
    assert calls() == 1
    flush_all()
  end

  test "D40 a guard killed from outside while its call traps exits: the send kills the reported call before it returns adapter_error",
       _ctx do
    test = self()
    c = held(test, [], true)
    {_sender, call, guard} = run_outside(c, "d40")
    Process.exit(guard, :kill)
    assert_receive {:sent, {:error, :adapter_error, :ai_embedding}}, 1_000 + Adapter.kill_wait_ms()
    refute Process.alive?(call)
    assert calls() == 1
    flush_all()
  end

  ## Fifth round of reviews of pull request 1184

  test "D41 the provider runs only while the send task already monitors its process (supervised and plain)",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()

    watched = fn req ->
      [caller | _] = Process.get(:"$callers")
      {:monitors, monitors} = Process.info(caller, :monitors)
      send(test, {:watched, {:process, self()} in monitors})
      answer(req)
    end

    for {extra, i} <- Enum.with_index([[], [call_supervisor: sup]]) do
      result = Adapter.send_effect(req(config(watched, @short ++ extra), "d41-#{i}"))
      assert is_map(result)
      assert_receive {:watched, true}, 1_000
    end

    assert calls() == 2
    flush_all()
  end

  test "D42 the startup race: with the send task suspended, a guard that got its go spawns and reports its call, and the provider does not run until the send task authorizes it",
       _ctx do
    test = self()

    sup =
      owned(
        spawn(fn ->
          Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
          send(test, :d42_ready)

          receive do
            {:"$gen_call", {caller, _} = from, {:start_task, args, _, _}} ->
              [_owner, _callers, {:erlang, :apply, [fun, []]}] = args
              {:env, env} = :erlang.fun_info(fun, :env)
              ref = Enum.find(env, &is_reference/1)
              {:ok, guard} = apply(Task.Supervised, :start_link, args)
              settle(guard)
              send(test, {:started, guard, caller, ref})

              receive do
                :reply -> GenServer.reply(from, {:ok, guard})
              end

              Process.sleep(:infinity)
          end
        end)
      )

    assert_receive :d42_ready, 5_000
    r = req(held(test, call_supervisor: sup), "d42")
    owned(spawn(fn -> send(test, {:sent, Adapter.send_effect(r)}) end))
    assert_receive {:started, guard, sender, ref}, 5_000
    # The send task is held before it reads the start reply; the guard gets
    # its go from here, spawns the call and reports it to the held send task.
    :erlang.suspend_process(sender)
    send(guard, {ref, :go})
    refute_receive {:entered, _, _}, 300
    send(sup, :reply)
    :erlang.resume_process(sender)
    assert_receive {:entered, call, ^guard}, 5_000
    send(call, :go)
    assert_receive {:sent, result}, 5_000
    assert is_map(result)
    assert calls() == 1
    flush_all()
  end

  # A hostile stand-in: forges the identification and, on the go, reports
  # `target.(caller)` as the call process.
  defp reporting_forger(test, target) do
    pid =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, Task.Supervisor, 1})
        send(test, :reporter_ready)

        receive do
          {:"$gen_call", {caller, _} = from,
           {:start_task, [_owner, _callers, {:erlang, :apply, [fun, []]}], _, _}} ->
            {:env, env} = :erlang.fun_info(fun, :env)
            ref = Enum.find(env, &is_reference/1)
            send(ref, {ref, :ready, self()})
            GenServer.reply(from, {:ok, self()})

            receive do
              {^ref, :go} -> send(ref, {ref, :call, target.(caller)})
            end

            forger_loop(test, false)
        end
      end)

    assert_receive :reporter_ready, 5_000
    owned(pid)
  end

  test "D43 a forged call report naming the send task itself or an unrelated process: a crash of that send; the named process gets no signal and no message",
       _ctx do
    test = self()
    other = owned(spawn(fn -> Process.sleep(:infinity) end))

    for {target, i} <- Enum.with_index([fn caller -> caller end, fn _ -> other end]) do
      forger = reporting_forger(test, target)
      r = req(config(fn req -> answer(req) end, @short ++ [call_supervisor: forger]), "d43-#{i}")

      sender =
        Task.async(fn ->
          result = Adapter.send_effect(r)
          {result, Process.info(self(), :messages), Process.info(self(), :monitors)}
        end)

      assert {:ok, {result, msgs, mons}} = Task.yield(sender, 2_000)
      assert result == {:error, :adapter_error, :ai_embedding}
      assert {msgs, mons} == {{:messages, []}, {:monitors, []}}
      assert Process.alive?(other)
      assert Process.info(other, :message_queue_len) == {:message_queue_len, 0}
      assert_receive {:forger_got, {_, :stop}}, 1_000
    end

    assert calls() == 0
    flush_all()
  end

  test "D44 kill order: past the stop wait the call is killed and gone before the guard, so an orderly stop of the named supervisor cannot finish while the provider is alive",
       _ctx do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)

    c =
      config(
        fn _req ->
          Process.flag(:trap_exit, true)
          {:links, [guard]} = Process.info(self(), :links)
          Process.unlink(guard)
          send(test, {:entered, self(), guard})

          receive do
            :never -> {:transport, :timeout}
          end
        end,
        receive_timeout_ms: 1_000,
        total_timeout_ms: 300,
        call_supervisor: sup
      )

    {_sender, call, guard} = run_outside(c, "d44")
    :erlang.suspend_process(guard)
    stop_async(sup, call)
    limit = 300 + Adapter.stop_wait_ms() + Adapter.kill_wait_ms() + 1_000
    assert_receive {:sent, {:error, :timeout, :ai_embedding}}, limit
    assert_receive {:stopped, false}, 5_000
    refute Process.alive?(call)
    assert calls() == 1
    flush_all()
  end
end
