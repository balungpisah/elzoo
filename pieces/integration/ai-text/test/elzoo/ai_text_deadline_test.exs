# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_text_test_helper.exs", __DIR__)

defmodule Elzoo.AiTextDeadlineTest do
  # The total deadline of one provider call (`total_timeout_ms`) and
  # `call_supervisor`, through `runtime/bounded-call`, with the scripted test
  # provider and the EffectIntent owner on the volatile Memory store (no
  # database).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Elzoo.AiText
  alias Elzoo.AiText.{Adapter, Conformance, Sink, TestHelper}
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost
  alias Elzoo.DurableLog.Memory

  @secret "sk-test-SECRET-t47"
  @task_supervisor {:supervisor, Task.Supervisor, 1}

  setup do
    %{intents: start_supervised!({Task.Supervisor, name: nil}, id: :intent)}
  end

  defp request, do: Conformance.request(:stall_past_total, "test-model")

  defp answer(_request), do: {:ok, {:raw, TestHelper.raw()}}

  defp config(respond, extra \\ Conformance.deadline_options()),
    do: config_sink(respond, Sink.to_pid(self()), extra)

  defp config_sink(respond, sink, extra \\ Conformance.deadline_options()) do
    parent = self()

    {:ok, c} =
      AiText.configure(
        [
          binding: Elzoo.AiText.TestBinding,
          tenant: "tenant-a",
          provider: Elzoo.AiText.TestProvider,
          provider_config: %{parent: parent, respond: respond},
          credentials: fn -> {:ok, @secret} end,
          models: ["test-model"],
          max_output_tokens: 1000,
          sink: sink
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
  # `:dispatch` to the delivery and the pid that ran `call/2` (when the
  # scripted call reported it).
  defp dispatch(c, ctx, ref, bound \\ 10_000) do
    {:ok, a} = AiText.admission(c, Conformance.declaration(request(), ref, 10_000))
    pid = owner(c, a, ctx)
    started = System.monotonic_time(:millisecond)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    key = a.key
    assert_receive {AiText, ^key, delivery}, bound
    elapsed = System.monotonic_time(:millisecond) - started
    caller = receive(do: ({:caller, p} -> p), after: (0 -> nil))
    # One send: the provider's call/2 ran exactly once for this dispatch.
    assert calls() == 1
    {delivery, elapsed, caller}
  end

  defp calls do
    receive do
      {:call, _, _} -> 1 + calls()
    after
      0 -> 0
    end
  end

  defp req(c, ref) do
    {:ok, a} = AiText.admission(c, Conformance.declaration(request(), ref, 10_000))

    %{
      context: c,
      key: a.key,
      attempt_id: "att-1",
      arguments: a.arguments,
      binding: Elzoo.AiText.TestBinding.__effect_intent_binding__().digest
    }
  end

  # send_effect/1 in a process of its own with the given trap-exit flag; it
  # reports its result, its trap-exit flag and its whole mailbox after the
  # return.
  defp send_in_process(r, trap) do
    test = self()

    spawn(fn ->
      Process.flag(:trap_exit, trap)
      result = Adapter.send_effect(r)

      send(
        test,
        {:sent, result, Process.info(self(), :trap_exit), Process.info(self(), :messages)}
      )
    end)

    assert_receive {:sent, result, flag, messages}, 10_000
    {result, flag, messages}
  end

  defp stall(test) do
    fn _request ->
      send(test, {:caller, self()})
      Process.sleep(20_000)
      {:transport, :timeout}
    end
  end

  defp drain do
    receive do
      {:call, _, _} -> drain()
      {:caller, _} -> drain()
      {AiText, _, _} -> drain()
    after
      0 -> :ok
    end
  end

  # What the scripted call records (its process, its ticks) and a sink that
  # reports, inside the delivery, whether that process is alive and how many
  # ticks it has made.
  defp observer do
    {:ok, obs} = Agent.start_link(fn -> %{call: nil, ticks: 0} end)
    obs
  end

  defp observed_sink(test, obs) do
    fn key, delivery ->
      %{call: call, ticks: ticks} = Agent.get(obs, & &1)
      send(test, {:at_sink, key, call, is_pid(call) and Process.alive?(call), ticks})
      send(test, {AiText, key, delivery})
      :ok
    end
  end

  test "T1 stall: a call that never returns is unknown{timeout} within 3,000 ms of :dispatch, its process dead when the sink runs; the send result is timeout; the kit check passes",
       ctx do
    test = self()
    obs = observer()

    stall = fn _request ->
      me = self()
      Agent.update(obs, &%{&1 | call: me})
      Process.sleep(20_000)
      {:transport, :timeout}
    end

    [%{id: id}] = Conformance.deadline_scenarios()
    c = config_sink(stall, observed_sink(test, obs))
    {delivery, elapsed, _} = dispatch(c, ctx, "stall", 3_000)
    assert {:outcome, _, {:unknown, :timeout}} = delivery
    assert elapsed >= 2_000 and elapsed <= 3_000, "elapsed #{elapsed} ms"
    # Observed inside the sink, before the delivery reached the test.
    # The stalled work registered its own pid, and that process was dead when
    # the sink ran.
    assert_received {:at_sink, _, call, alive_at_sink, 0}
    assert is_pid(call) and call != self(), inspect(call)
    refute alive_at_sink

    assert :ok ==
             Conformance.check_deadline(id, delivery, 1, %{
               elapsed_ms: elapsed,
               exchange_stopped: not alive_at_sink
             })

    # The send result is the timeout failure, mapped by the Binding to
    # timed_out / unknown / unclassified.
    {result, _, _} = send_in_process(req(config(stall(self())), "stall-direct"), false)
    assert result == {:error, :timeout, :ai_text}
    assert calls() == 1
    drain()
  end

  test "T2 drip without trip: a call that ticks every 250 ms and never returns is unknown{timeout} by 3,000 ms; it ticked before the delivery, was dead when the sink ran and ticks no more",
       ctx do
    test = self()
    obs = observer()

    drip = fn _request ->
      me = self()
      Agent.update(obs, &%{&1 | call: me})

      Stream.repeatedly(fn ->
        Process.sleep(Conformance.drip_interval_ms())
        Agent.update(obs, &%{&1 | ticks: &1.ticks + 1})
      end)
      |> Stream.run()
    end

    c = config_sink(drip, observed_sink(test, obs))
    {delivery, elapsed, _} = dispatch(c, ctx, "drip", 3_000)
    assert {:outcome, _, {:unknown, :timeout}} = delivery
    assert elapsed >= 2_000 and elapsed <= 3_000, "elapsed #{elapsed} ms"
    assert_received {:at_sink, _, call, alive_at_sink, ticks_at_sink}
    assert is_pid(call) and call != self(), inspect(call)
    refute alive_at_sink
    # 2,000 ms of 250 ms steps: about 8 ticks before the stop.
    assert ticks_at_sink >= 4, inspect(ticks_at_sink)
    Process.sleep(3 * Conformance.drip_interval_ms())
    assert Agent.get(obs, & &1.ticks) == ticks_at_sink
  end

  test "T3 under the bound: a call that answers after 1,500 ms with total_timeout_ms 2,000 gives the completed envelope and sink outcome of an immediate answer" do
    slow = fn request ->
      Process.sleep(1_500)
      answer(request)
    end

    # The same request identity, so the two envelopes differ only in the seal,
    # which each Config's own key makes.
    now_r = req(config(&answer/1), "t3")
    slow_r = req(config(slow), "t3")
    assert now_r.key == slow_r.key
    key = now_r.key

    {now_env, _, _} = send_in_process(now_r, false)
    assert_receive {AiText, ^key, {:outcome, "att-1", {:completed, now_body}}}, 1_000
    started = System.monotonic_time(:millisecond)
    {slow_env, _, _} = send_in_process(slow_r, false)
    assert System.monotonic_time(:millisecond) - started >= 1_500
    assert_receive {AiText, ^key, {:outcome, "att-1", {:completed, slow_body}}}, 1_000
    assert slow_body == now_body

    assert %{"outcome" => "completed", "value" => %{"seal" => now_seal}} = now_env
    assert %{"outcome" => "completed", "value" => %{"seal" => slow_seal}} = slow_env
    unseal = &put_in(&1, ["value", "seal"], nil)
    assert unseal.(slow_env) == unseal.(now_env)
    refute slow_seal == now_seal

    for {env, r} <- [{now_env, now_r}, {slow_env, slow_r}] do
      assert Adapter.validate_result(env, r) == :ok
      assert Adapter.authenticate(env, r) == :ok
    end

    assert calls() == 2
    drain()
  end

  test "T4 failures inside the call: a raise, throw or exit, and a call process killed by a linked process, are adapter_error; the sender returns with its trap-exit flag and an empty mailbox; no credential in the logs",
       ctx do
    test = self()

    linked_kill = fn _request ->
      send(test, {:caller, self()})
      me = self()
      spawn_link(fn -> Process.exit(me, :kill) end)
      Process.sleep(20_000)
      {:transport, :timeout}
    end

    failing =
      [
        fn _ -> raise "boom " <> @secret end,
        fn _ -> throw({:boom, @secret}) end,
        fn _ -> exit({:boom, @secret}) end,
        linked_kill
      ]
      |> Enum.with_index()

    log =
      capture_log([level: :debug], fn ->
        for {respond, i} <- failing do
          {delivery, elapsed, _} = dispatch(config(respond), ctx, "fail-#{i}")
          # The tag adapter_error is Contract outcome unknown{provider_error}.
          assert {:outcome, _, {:unknown, :provider_error}} = delivery
          assert elapsed < 2_000, "elapsed #{elapsed} ms"

          for trap <- [false, true] do
            {result, flag, messages} = send_in_process(req(config(respond), "f#{i}#{trap}"), trap)
            assert result == {:error, :adapter_error, :ai_text}
            assert flag == {:trap_exit, trap}, inspect({i, trap})
            assert messages == {:messages, []}, inspect({i, trap, messages})
            assert calls() == 1
            drain()
          end
        end

        # The overrun, from a sender with each trap-exit flag.
        for trap <- [false, true] do
          {result, flag, messages} = send_in_process(req(config(stall(test)), "o#{trap}"), trap)
          assert result == {:error, :timeout, :ai_text}
          assert flag == {:trap_exit, trap}
          assert messages == {:messages, []}
          assert calls() == 1
          drain()
        end
      end)

    refute log =~ @secret
  end

  test "T5 total_timeout_ms: 1..3,600,000, default 600,000, no ordering rule against receive_timeout_ms; the kit's deadline constants" do
    base = [
      binding: Elzoo.AiText.TestBinding,
      tenant: "tenant-a",
      provider: Elzoo.AiText.TestProvider,
      credentials: fn -> {:ok, @secret} end,
      models: ["test-model"],
      sink: fn _, _ -> :ok end
    ]

    assert {:ok, %{total_timeout_ms: 600_000, call_supervisor: nil}} = AiText.configure(base)

    for ok <- [1, 3_600_000] do
      assert {:ok, %{total_timeout_ms: ^ok}} = AiText.configure(base ++ [total_timeout_ms: ok])
    end

    assert {:ok, %{receive_timeout_ms: 600_000, total_timeout_ms: 1_000}} =
             AiText.configure(base ++ [receive_timeout_ms: 600_000, total_timeout_ms: 1_000])

    for bad <- [0, 3_600_001, 1.0, :infinity, nil, "1000"] do
      assert {:error, :configuration} = AiText.configure(base ++ [total_timeout_ms: bad])
    end

    # struct!/2 with only the enforced keys (as Elzoo.AiBatch.text_config/1
    # builds it) gets the defaults.
    {:ok, c} = AiText.configure(base)

    enforced =
      Map.take(
        c,
        [:binding, :tenant, :provider, :provider_config, :credentials] ++
          [:models, :max_request_bytes, :max_output_tokens] ++
          [:receive_timeout_ms, :sink, :seal_key]
      )

    built = struct!(Elzoo.AiText.Config, enforced)
    assert {built.total_timeout_ms, built.call_supervisor} == {600_000, nil}

    # The kit.
    assert Conformance.deadline_scenarios() == [%{id: :stall_past_total, stub: :stall, extra: %{}}]
    [%{id: id}] = Conformance.deadline_scenarios()
    refute id in Conformance.ids()
    assert length(Conformance.scenarios()) == 15
    assert Conformance.deadline_options() == [receive_timeout_ms: 1_000, total_timeout_ms: 2_000]
    assert Conformance.drip_interval_ms() == 250
    assert %{"model" => "m"} = Conformance.request(id, "m")
    good = {:outcome, "a", {:unknown, :timeout}}
    seen = %{elapsed_ms: 3_000, exchange_stopped: true}
    assert :ok == Conformance.check_deadline(id, good, 1, seen)
    assert {:error, ^id, {:requests, 2}} = Conformance.check_deadline(id, good, 2, seen)

    assert {:error, ^id, :outcome} =
             Conformance.check_deadline(id, {:outcome, "a", {:unknown, :transport}}, 1, seen)

    assert {:error, ^id, :elapsed} =
             Conformance.check_deadline(id, good, 1, %{seen | elapsed_ms: 3_001})

    assert {:error, ^id, :exchange_running} =
             Conformance.check_deadline(id, good, 1, %{seen | exchange_stopped: false})

    assert {:error, :other, :unknown_scenario} = Conformance.check_deadline(:other, good, 1, seen)
    # check/3 is for scenarios/0 and image_scenarios/0 and refuses the deadline id.
    assert {:error, ^id, :unknown_scenario} = Conformance.check(id, good, 1)
  end

  ## call_supervisor

  test "T6 call_supervisor: nil, :owner, a pid and the name forms are accepted and kept; other values are refused" do
    respond = &answer/1

    for v <- [
          nil,
          :owner,
          self(),
          :some_name,
          {:global, :x},
          {:via, Registry, {:reg, :x}},
          {:x, node()}
        ] do
      assert config(respond, call_supervisor: v).call_supervisor == v
    end

    base = [
      binding: Elzoo.AiText.TestBinding,
      tenant: "tenant-a",
      provider: Elzoo.AiText.TestProvider,
      credentials: fn -> {:ok, @secret} end,
      models: ["test-model"],
      sink: fn _, _ -> :ok end
    ]

    for v <- ["sup", {"x", :nonode@nohost}, {:via, "Registry", :x}, 1, true, false, []] do
      assert AiText.configure(base ++ [call_supervisor: v]) == {:error, :configuration},
             inspect(v)
    end
  end

  defp task_supervisor?(pid) do
    :erlang.process_info(pid, {:dictionary, :"$initial_call"}) ==
      {{:dictionary, :"$initial_call"}, @task_supervisor}
  catch
    _, _ -> false
  end

  # The call's guard: the call process's link that is not a Task.Supervisor.
  defp guard_of(call) do
    {:links, links} = Process.info(call, :links)
    [guard] = Enum.reject(links, &task_supervisor?/1)
    guard
  end

  # A call that reports {:entered, itself, its guard} and blocks until :go.
  defp held(test, extra) do
    config(
      fn request ->
        send(test, {:entered, self(), guard_of(self())})

        receive do
          :go -> answer(request)
        end
      end,
      [receive_timeout_ms: 1_000, total_timeout_ms: 60_000] ++ extra
    )
  end

  test "T7 default: a send in flight in a task of a Task.Supervisor with max_children 2 leaves room for a second task" do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link(max_children: 2)
    r = req(held(test, []), "t7")
    task = Task.Supervisor.async_nolink(sup, fn -> Adapter.send_effect(r) end)
    assert_receive {:entered, call, _guard}, 5_000
    refute call in Task.Supervisor.children(sup)
    second = Task.Supervisor.async_nolink(sup, fn -> :second end)
    assert {:ok, :second} = Task.yield(second, 5_000)
    send(call, :go)
    assert {:ok, result} = Task.yield(task, 5_000)
    assert is_map(result)
    assert calls() == 1
  end

  test "T8 call_supervisor :owner: Supervisor.stop of the send's Task.Supervisor returns with the call process dead, while its guard is suspended" do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    on_exit(fn -> Process.exit(sup, :kill) end)
    r = req(held(test, call_supervisor: :owner), "t8")
    _task = Task.Supervisor.async_nolink(sup, fn -> Adapter.send_effect(r) end)
    assert_receive {:entered, call, guard}, 5_000
    was_child = call in Task.Supervisor.children(sup)
    :erlang.suspend_process(guard)

    spawn(fn ->
      :ok = Supervisor.stop(sup)
      send(test, {:stopped, Process.alive?(call)})
    end)

    assert_receive {:stopped, false}, 10_000
    assert was_child
    :erlang.resume_process(guard)
    assert calls() == 1
  end

  ## The fallback after :not_started

  # A send in a process of its own that reports its result, its elapsed time,
  # its messages and its monitors.
  defp probe(r) do
    test = self()

    spawn(fn ->
      started = System.monotonic_time(:millisecond)
      result = Adapter.send_effect(r)
      elapsed = System.monotonic_time(:millisecond) - started

      send(
        test,
        {:probed, result, elapsed, Process.info(self(), :messages), Process.info(self(), :monitors)}
      )
    end)
  end

  defp probed(bound) do
    assert_receive {:probed, result, elapsed, messages, monitors}, bound
    assert messages == {:messages, []}, inspect(messages)
    assert monitors == {:monitors, []}, inspect(monitors)
    {result, elapsed}
  end

  test "T9 a pid or a name that does not start the call runs it once in the plain form; nothing else is called" do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}, 5_000
    {:ok, agent} = Agent.start(fn -> :ok end)
    {:ok, full} = Task.Supervisor.start_link(max_children: 0)

    for {v, i} <- Enum.with_index([dead, agent, :t9_unregistered, full]) do
      c = config(&answer/1, receive_timeout_ms: 1_000, total_timeout_ms: 1_000, call_supervisor: v)
      probe(req(c, "t9-#{i}"))
      {result, _} = probed(1_000 + 5_000 + 1_000)
      assert is_map(result), inspect({v, result})
      assert calls() == 1, inspect(v)
    end

    assert Process.alive?(agent) and Process.alive?(full)
    assert Process.info(agent, :message_queue_len) == {:message_queue_len, 0}
    drain()
  end

  test "T10 a start refused 2,400 ms into the budget: the plain run gets only the time left of total_timeout_ms" do
    test = self()

    # Claims to be a Task.Supervisor and refuses the start after 2,400 ms.
    sup =
      spawn(fn ->
        Process.put(:"$initial_call", @task_supervisor)
        send(test, :stand_in_ready)

        receive do
          {:"$gen_call", from, {:start_task, _args, _, _}} ->
            Process.sleep(2_400)
            GenServer.reply(from, {:error, :max_children})
        end

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn -> Process.exit(sup, :kill) end)
    assert_receive :stand_in_ready, 5_000

    c =
      config(stall(test), receive_timeout_ms: 1_000, total_timeout_ms: 4_000, call_supervisor: sup)

    probe(req(c, "t10"))
    {result, elapsed} = probed(4_000 + 5_000 + 1_000)
    assert result == {:error, :timeout, :ai_text}
    # About 4,000 ms; a full new budget for the plain run would give about
    # 6,400 ms.
    assert elapsed >= 4_000 and elapsed < 5_200, inspect(elapsed)
    assert calls() == 1
    drain()
  end

  ## A named supervisor, a pending start and an exhausted fallback

  @short [receive_timeout_ms: 1_000, total_timeout_ms: 1_000]

  test "T11 call_supervisor naming a Task.Supervisor that the send does not run under: the call is its child; Supervisor.stop returns with the call dead while its guard is suspended; the send gets adapter_error" do
    test = self()
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    on_exit(fn -> Process.exit(sup, :kill) end)
    r = req(held(test, call_supervisor: sup), "t11")
    spawn(fn -> send(test, {:sent, Adapter.send_effect(r)}) end)
    assert_receive {:entered, call, guard}, 5_000
    was_child = call in Task.Supervisor.children(sup)
    :erlang.suspend_process(guard)

    spawn(fn ->
      :ok = Supervisor.stop(sup)
      send(test, {:stopped, Process.alive?(call)})
    end)

    assert_receive {:stopped, false}, 10_000
    assert was_child
    :erlang.resume_process(guard)
    assert_receive {:sent, {:error, :adapter_error, :ai_text}}, 10_000
    assert calls() == 1
    drain()
  end

  test "T12 a start request queued in a suspended Task.Supervisor at the bound is a timeout; the late start never invokes the provider" do
    {:ok, sup} = Task.Supervisor.start_link()
    on_exit(fn -> Process.exit(sup, :kill) end)
    :erlang.suspend_process(sup)
    probe(req(config(&answer/1, @short ++ [call_supervisor: sup]), "t12"))
    {result, elapsed} = probed(1_000 + 5_000 + 1_000)
    assert result == {:error, :timeout, :ai_text}
    assert elapsed < 2_000, inspect(elapsed)
    # The start request reached the suspended supervisor and waits there.
    {:messages, queued} = Process.info(sup, :messages)

    assert Enum.any?(queued, &match?({:"$gen_call", _, {:start_task, _, _, _}}, &1)),
           inspect(queued)

    :erlang.resume_process(sup)
    # The late child finds its guard gone and ends without calling the
    # provider; ELZ-507 lets it end after the return.
    assert no_children(sup, 2_000)
    refute_receive {:call, _, _}, 500
    assert calls() == 0
    drain()
  end

  defp no_children(sup, ms) do
    cond do
      Task.Supervisor.children(sup) == [] -> true
      ms <= 0 -> false
      true -> Process.sleep(20) && no_children(sup, ms - 20)
    end
  end

  # Claims to be a Task.Supervisor and traps exits, so it lives on through its
  # child's exit. It starts the real child, lets it identify itself, reports
  # it and replies `{:ok, nil}` (a start that does not commit); it reports the
  # release, {:terminate_child, pid}, as {:release, pid} and never answers it.
  defp silent_stand_in(test) do
    pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        Process.put(:"$initial_call", @task_supervisor)
        send(test, :stand_in_ready)

        receive do
          {:"$gen_call", from, {:start_task, args, _, _}} ->
            {:ok, child} = apply(Task.Supervised, :start_link, args)
            settle(child)
            send(test, {:child, child})
            GenServer.reply(from, {:ok, nil})
        end

        silent_loop(test)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive :stand_in_ready, 5_000
    pid
  end

  defp silent_loop(test) do
    receive do
      {:"$gen_call", _from, {:terminate_child, pid}} -> send(test, {:release, pid})
      _ -> :ok
    end

    silent_loop(test)
  end

  # Waits until `pid` (and each process linked to it other than the caller)
  # is waiting in a receive, or has ended.
  defp settle(pid) do
    {:links, links} = Process.info(pid, :links) || {:links, []}

    if Enum.all?([pid | links -- [self()]], &settled?/1),
      do: :ok,
      else: :erlang.yield() && settle(pid)
  end

  defp settled?(pid), do: Process.info(pid, :status) in [nil, {:status, :waiting}]

  test "T13 a release the supervisor never answers exhausts the budget: a timeout within the second bound and no provider call" do
    test = self()
    sup = silent_stand_in(test)
    probe(req(config(&answer/1, @short ++ [call_supervisor: sup]), "t13"))
    {result, elapsed} = probed(1_000 + 5_000 + 1_000)
    # The :not_started comes only after the guard's cleanup bound, past the
    # deadline, so no time is left and the plain run does no provider work.
    assert result == {:error, :timeout, :ai_text}
    assert elapsed <= 1_000 + 5_000 + 1_000, inspect(elapsed)
    assert_received {:child, child}
    # The stand-in lived through its child's exit and was asked for the
    # release.
    assert_received {:release, ^child}
    refute Process.alive?(child)
    assert Process.alive?(sup)
    assert calls() == 0
    drain()
  end
end
