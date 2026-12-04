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

  defp config(respond, extra \\ Conformance.deadline_options()) do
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
  # `:dispatch` to the delivery and the pid that ran `call/2` (when the
  # scripted call reported it).
  defp dispatch(c, ctx, ref) do
    {:ok, a} = AiText.admission(c, Conformance.declaration(request(), ref, 10_000))
    pid = owner(c, a, ctx)
    started = System.monotonic_time(:millisecond)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    key = a.key
    assert_receive {AiText, ^key, delivery}, 10_000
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

  test "T1 stall: a call that never returns is unknown{timeout} within 3,000 ms of :dispatch, its process dead at delivery; the send result is timeout; the kit check passes",
       ctx do
    [%{id: id}] = Conformance.deadline_scenarios()
    {delivery, elapsed, caller} = dispatch(config(stall(self())), ctx, "stall")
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
    {result, _, _} = send_in_process(req(config(stall(self())), "stall-direct"), false)
    assert result == {:error, :timeout, :ai_text}
    assert calls() == 1
    drain()
  end

  test "T2 drip without trip: a call that ticks every 250 ms and never returns is unknown{timeout} by 3,000 ms; no tick after the delivery",
       ctx do
    test = self()

    drip = fn _request ->
      send(test, {:caller, self()})

      Stream.repeatedly(fn ->
        Process.sleep(Conformance.drip_interval_ms()) && send(test, :tick)
      end)
      |> Stream.run()
    end

    {delivery, elapsed, caller} = dispatch(config(drip), ctx, "drip")
    assert {:outcome, _, {:unknown, :timeout}} = delivery
    assert elapsed >= 2_000 and elapsed <= 3_000, "elapsed #{elapsed} ms"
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

  test "T3 under the bound: a call that answers after 1,500 ms with total_timeout_ms 2,000 completes as an immediate answer does",
       ctx do
    slow = fn request ->
      Process.sleep(1_500)
      answer(request)
    end

    {now, _, _} = dispatch(config(&answer/1), ctx, "now")
    {delivery, elapsed, _} = dispatch(config(slow), ctx, "slow")
    assert elapsed >= 1_500
    assert {:outcome, _, {:completed, slow_body}} = delivery
    assert {:outcome, _, {:completed, now_body}} = now
    assert Map.drop(slow_body, [:seal]) == Map.drop(now_body, [:seal])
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
    [%{id: id, stub: :stall}] = Conformance.deadline_scenarios()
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
    r = req(held(test, call_supervisor: :owner), "t8")
    _task = Task.Supervisor.async_nolink(sup, fn -> Adapter.send_effect(r) end)
    assert_receive {:entered, call, guard}, 5_000
    assert call in Task.Supervisor.children(sup)
    :erlang.suspend_process(guard)

    spawn(fn ->
      :ok = Supervisor.stop(sup)
      send(test, {:stopped, Process.alive?(call)})
    end)

    assert_receive {:stopped, false}, 10_000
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

  test "T10 a start refused 800 ms into the budget: the plain run gets only the time left of total_timeout_ms" do
    test = self()

    # Claims to be a Task.Supervisor and refuses the start after 800 ms.
    sup =
      spawn(fn ->
        Process.put(:"$initial_call", @task_supervisor)
        send(test, :stand_in_ready)

        receive do
          {:"$gen_call", from, {:start_task, _args, _, _}} ->
            Process.sleep(800)
            GenServer.reply(from, {:error, :max_children})
        end

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn -> Process.exit(sup, :kill) end)
    assert_receive :stand_in_ready, 5_000

    c =
      config(stall(test), receive_timeout_ms: 1_000, total_timeout_ms: 1_000, call_supervisor: sup)

    probe(req(c, "t10"))
    {result, elapsed} = probed(1_000 + 5_000 + 1_000)
    assert result == {:error, :timeout, :ai_text}
    # About 1,000 ms; a full new budget for the plain run would give about
    # 1,800 ms.
    assert elapsed >= 1_000 and elapsed < 1_400, inspect(elapsed)
    assert calls() == 1
    drain()
  end
end
