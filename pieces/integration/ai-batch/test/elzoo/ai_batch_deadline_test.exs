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
    dispatch(owner(c.submit_binding, c, a, ctx), a.key)
  end

  defp write(:cancel, c, ctx, ref) do
    {:ok, a} = AiBatch.admit_cancel(c, Conformance.cancel_declaration(@job, ref, 10_000))
    dispatch(owner(c.cancel_binding, c, a, ctx), a.key)
  end

  defp dispatch(pid, key) do
    started = System.monotonic_time(:millisecond)
    {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {AiBatch, ^key, delivery}, 10_000
    {delivery, System.monotonic_time(:millisecond) - started}
  end

  defp read(:status, c), do: timed(fn -> AiBatch.status(c, @job) end)
  defp read(:results, c), do: timed(fn -> AiBatch.results(c, @job, 0, join(c)) end)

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

      pid = caller()
      assert is_pid(pid) and not Process.alive?(pid), inspect(id)
      assert elapsed >= 2_000, inspect({id, elapsed})

      assert :ok ==
               Conformance.check_deadline(id, observed, calls(op), %{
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
end
