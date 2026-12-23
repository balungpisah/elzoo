# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/jobs_test_helper.exs", __DIR__)

defmodule Elzoo.JobsTest.ForeignWorker do
  use Oban.Worker

  @impl true
  def perform(_job), do: :ok
end

defmodule Elzoo.JobsTest do
  use ExUnit.Case, async: false
  alias Elzoo.Jobs
  alias Elzoo.Jobs.{Relay, TestHelper, TestRepo, Worker}
  alias Elzoo.JobsTest.ForeignWorker
  alias Elzoo.DurableLog.{Memory, Writer}

  @fold %{
    initial: 0,
    kinds: %{"event" => :state_bearing},
    versions: [1],
    destinations: ["jobs"],
    reduce: &__MODULE__.count/4
  }
  @limits %{max_record_bytes: 256, max_batch_size: 4, max_checkpoint_bytes: 10_000}
  def count(n, _, _, _), do: n + 1

  setup_all do
    prefix = TestHelper.setup_database!()
    on_exit(fn -> TestHelper.drop!(prefix) end)
    %{prefix: prefix}
  end

  setup %{prefix: prefix} do
    TestRepo.query!(
      "truncate #{prefix}.oban_jobs, #{prefix}.elzoo_job_completions restart identity",
      [],
      log: false
    )

    :ok
  end

  defp oban(ctx, name, queues \\ []),
    do: start_supervised!({Oban, TestHelper.oban_opts(name, ctx.prefix, queues)}, id: name) && name

  test "unique changeset per (queue, job_key); enqueue returns only persisted ids", ctx do
    o = oban(ctx, JobsUnique)
    {:ok, a} = Jobs.enqueue(o, Jobs.changeset("q", "k", 3))
    {:ok, b} = Jobs.enqueue(o, Jobs.changeset("q", "k", 3))
    {:ok, c} = Jobs.enqueue(o, Jobs.changeset("other", "k", 3))
    assert a == b and a != c
    assert {:ok, {^a, "available"}} = Jobs.state(o, "q", "k")
    assert {:ok, :absent} = Jobs.state(o, "q", "missing")
    assert {:ok, 1} = Jobs.cancel(o, "q", "k")
    assert {:ok, {^a, "cancelled"}} = Jobs.state(o, "q", "k")
  end

  test "foreign_job_is_not_reached", ctx do
    o = oban(ctx, JobsForeign)
    args = %{"v" => 1, "queue" => "q", "job_key" => "k"}
    {:ok, %Oban.Job{id: other_queue}} = Oban.insert(o, ForeignWorker.new(args, queue: "other_q"))
    {:ok, %Oban.Job{id: same_queue}} = Oban.insert(o, ForeignWorker.new(args, queue: "q"))

    {:ok, %Oban.Job{id: own_worker_other_queue}} =
      Oban.insert(o, Worker.new(args, queue: "other_q"))

    foreign = [other_queue, same_queue, own_worker_other_queue]

    foreign_states = fn ->
      for id <- foreign, do: Jobs.state_by_id(o, id)
    end

    available = [
      {:ok, {other_queue, "available"}},
      {:ok, {same_queue, "available"}},
      {:ok, {own_worker_other_queue, "available"}}
    ]

    assert foreign_states.() == available

    # no job of the Piece: the foreign jobs are not reported nor cancelled
    assert Jobs.state(o, "q", "k") == {:ok, :absent}
    assert Jobs.states(o, "q", "k") == {:ok, []}
    assert Jobs.cancel(o, "q", "k") == {:ok, 0}
    assert foreign_states.() == available

    # a job of the Piece beside them: only it is reported and cancelled
    {:ok, p} = Jobs.enqueue(o, Jobs.changeset("q", "k", 3))
    assert p not in foreign
    assert Jobs.state(o, "q", "k") == {:ok, {p, "available"}}
    assert Jobs.states(o, "q", "k") == {:ok, [{p, "available"}]}
    assert Jobs.cancel(o, "q", "k") == {:ok, 1}
    assert Jobs.state_by_id(o, p) == {:ok, {p, "cancelled"}}
    assert foreign_states.() == available
  end

  test "own_job_is_reached", ctx do
    o = oban(ctx, JobsOwn)
    {:ok, id} = Jobs.enqueue(o, Jobs.changeset("q2", "k2", 3))
    assert Jobs.state(o, "q2", "k2") == {:ok, {id, "available"}}
    assert Jobs.states(o, "q2", "k2") == {:ok, [{id, "available"}]}
    assert Jobs.cancel(o, "q2", "k2") == {:ok, 1}
    assert Jobs.state(o, "q2", "k2") == {:ok, {id, "cancelled"}}
    assert Jobs.states(o, "q2", "k2") == {:ok, [{id, "cancelled"}]}
  end

  test "a held unique lock yields {:retry, :unique_lock_held}, never a false enqueue (O3 rule)",
       ctx do
    o = oban(ctx, JobsLock)
    parent = self()

    holder =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          {:ok, _} = Jobs.enqueue(o, Jobs.changeset("q", "held", 3))
          send(parent, :held)
          receive do: (:rollback -> TestRepo.rollback(:probe))
        end)
      end)

    assert_receive :held, 5_000
    assert Jobs.enqueue(o, Jobs.changeset("q", "held", 3)) == {:retry, :unique_lock_held}
    send(holder.pid, :rollback)
    Task.await(holder)
    assert {:ok, :absent} = Jobs.state(o, "q", "held")
    assert {:ok, id} = Jobs.enqueue(o, Jobs.changeset("q", "held", 3))
    assert is_integer(id)
  end

  test "worker dispatches by queue, traps linked exits, refuses unknown args versions" do
    job = fn args -> %Oban.Job{id: 1, attempt: 1, args: args} end

    assert Worker.perform(job.(%{"v" => 2, "queue" => "w", "job_key" => "k"})) ==
             {:cancel, :unsupported_version}

    assert Worker.perform(job.(%{"v" => 1, "queue" => "unregistered", "job_key" => "k"})) ==
             {:snooze, 5}

    :ok =
      Jobs.register("w", %{
        perform: fn _ ->
          pid = spawn_link(fn -> exit(:boom) end)
          ref = Process.monitor(pid)
          receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
          {:snooze, 2}
        end,
        backoff: fn _ -> 7 end
      })

    on_exit(fn -> Jobs.unregister("w") end)
    assert Worker.perform(job.(%{"v" => 1, "queue" => "w", "job_key" => "k"})) == {:snooze, 2}
    assert Process.flag(:trap_exit, false) == false
    assert Worker.backoff(job.(%{"v" => 1, "queue" => "w", "job_key" => "k"})) == 7
  end

  test "unregister is :ok also for a queue that was never registered" do
    assert Jobs.unregister("never-registered") == :ok
    :ok = Jobs.register("once", %{perform: fn _ -> :ok end, backoff: fn _ -> 1 end})
    assert Jobs.unregister("once") == :ok
    assert Jobs.runner("once") == nil
    assert Jobs.unregister("once") == :ok
  end

  test "an exit escaping the runner is a non-attempt outcome: snooze, never an Oban error" do
    :ok =
      Jobs.register("exits", %{
        perform: fn _ -> GenServer.call(spawn(fn -> Process.sleep(1_000) end), :hang, 10) end,
        backoff: fn _ -> 1 end
      })

    on_exit(fn -> Jobs.unregister("exits") end)
    job = %Oban.Job{id: 1, attempt: 1, args: %{"v" => 1, "queue" => "exits", "job_key" => "k"}}
    assert Worker.perform(job) == {:snooze, 5}
  end

  test "a real Oban execution reaches the registered runner", ctx do
    parent = self()

    :ok =
      Jobs.register("real", %{
        perform: fn %Oban.Job{args: args} ->
          send(parent, {:ran, args["job_key"]})
          :ok
        end,
        backoff: fn _ -> 1 end
      })

    on_exit(fn -> Jobs.unregister("real") end)
    o = oban(ctx, JobsReal, real: 2)
    {:ok, id} = Jobs.enqueue(o, Jobs.changeset("real", "x", 2))
    assert_receive {:ran, "x"}, 10_000
    TestHelper.poll(fn -> Jobs.state(o, "real", "x") == {:ok, {id, "completed"}} end)
  end

  @relay_events [:append, :run, :tick, :stop, :restart, :done, :skip, :raise, :lost_ack]
  @relay_extra [:mixed, :invalid, :exit, :fail_ack, :fail_read, :crash, :race_ab, :race_ba]
  @relay_stream "jobs/relay"
  @tag :relay_history
  @tag timeout: 120_000
  test "ELZ-611 relay deliveries agree with an independent offer and acknowledgment history" do
    seed = String.to_integer(System.get_env("ELZOO_RELAY_SEED", "611"))
    :rand.seed(:exsss, {611, seed, 1})
    alphabet = @relay_events ++ @relay_extra
    {count, depth} = if System.get_env("ELZOO_RELAY_SOAK") == "1", do: {40, 24}, else: {8, 8}

    histories =
      case System.get_env("ELZOO_RELAY_REPLAY") do
        nil ->
          pairs = for a <- @relay_events, b <- @relay_events, do: [a, b]
          core = [:append, :run, :skip]
          triples = for a <- core, b <- core, c <- core, do: [a, b, c]

          directed = [
            [:append, :append, :append, :skip, :run, :tick, :done, :run, :run],
            [:append, :append, :mixed, :run, :run],
            [:append, :invalid, :run, :exit, :run, :raise, :run, :done, :run],
            [:append, :fail_read, :run],
            [:append, :fail_ack, :run, :run],
            [:append, :lost_ack, :run, :restart, :run],
            [:append, :crash, :restart, :run],
            [:append, :timer_crash, :run],
            [:append, :append, :race_ab],
            [:append, :append, :race_ba],
            [:append, :stop, :append, :restart, :tick]
          ]

          random = for _ <- 1..count, do: for(_ <- 1..depth, do: Enum.random(alphabet))
          Enum.map(@relay_events, &[&1]) ++ pairs ++ triples ++ directed ++ random

        replay ->
          [
            Enum.map(String.split(replay, ",", trim: true), fn s ->
              Enum.find([:timer_crash | alphabet], &(Atom.to_string(&1) == s)) ||
                flunk("unknown relay event #{s}")
            end)
          ]
      end

    supervisor = start_supervised!(Task.Supervisor)
    trial = &relay_trial(supervisor, &1)
    start = System.monotonic_time(:millisecond)

    for trace <- histories do
      case trial.(trace) do
        :ok ->
          :ok

        {:failure, tag, expected, actual} ->
          candidate = shrink_relay(trace, tag, trial)

          {minimal, expected, actual} =
            case trial.(candidate) do
              {:failure, ^tag, wanted, observed} -> {candidate, wanted, observed}
              _ -> {trace, expected, {:intermittent, actual}}
            end

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(expected, limit: 10)} observed=#{inspect(actual, limit: 10)}\n" <>
              "ELZOO_RELAY_SEED=#{seed} ELZOO_RELAY_REPLAY=#{Enum.join(minimal, ",")} mix test --only relay_history pieces/integration/jobs/test/elzoo/jobs_test.exs"
          )
      end
    end

    IO.puts(
      "ELZOO relay histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink_relay(trace, tag, trial) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial.(candidate)), do: candidate
      end)

    if shorter, do: shrink_relay(shorter, tag, trial), else: trace
  end

  defp relay_expect(_, same, same), do: :ok
  defp relay_expect(tag, expected, observed), do: throw({:failure, tag, expected, observed})

  defp child(dyn, spec) do
    {:ok, pid} =
      DynamicSupervisor.start_child(dyn, Supervisor.child_spec(spec, restart: :temporary))

    pid
  end

  defp relay_trial(supervisor, trace) do
    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        {:ok, dyn} = DynamicSupervisor.start_link(strategy: :one_for_one)

        try do
          mem = child(dyn, {Memory, [fold: @fold, limits: @limits]})
          store = Memory.store(mem)

          writer =
            child(
              dyn,
              {Writer, [store: store, stream: @relay_stream, fold: @fold, limits: @limits]}
            )

          probe = child(dyn, {Agent, fn -> %{mode: :done, calls: [], gates: %{}, main: nil} end})
          ctx = %{dyn: dyn, store: store, writer: writer, probe: probe, supervisor: supervisor}
          start_primary(ctx)
          initial = %{head: 0, pending: [], calls: [], mode: :done, fault: nil, running: true}
          observe_relay(ctx, initial)

          Enum.reduce(trace, initial, fn event, m ->
            next = relay_step(ctx, m, event)
            observe_relay(ctx, next)
            next
          end)

          :ok
        rescue
          e ->
            [{mod, fun, _, _} | _] = __STACKTRACE__
            {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
        catch
          {:failure, _, _, _} = failure -> failure
          :exit, reason when is_atom(reason) -> {:failure, {:caller_exit, reason}, :returned, :exit}
        after
          if Process.alive?(dyn), do: Supervisor.stop(dyn)
        end
      end)

    case Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} when is_atom(reason) -> {:failure, {:caller_exit, reason}, :returned, :exit}
      {:exit, _} -> {:failure, :caller_exit, :returned, :exit}
      nil -> {:failure, :caller_timeout, :returned, :timeout}
    end
  end

  defp relay_key(n), do: "#{@relay_stream}/#{n}/1"
  defp call_for(role, n), do: {role, n, relay_key(n), "offer-#{n}"}
  defp primary(ctx), do: Agent.get(ctx.probe, & &1.main)

  defp start_primary(ctx) do
    pid = start_relay(ctx, :main, :manual)
    Agent.update(ctx.probe, &%{&1 | main: pid})
  end

  defp start_relay(ctx, role, interval) do
    handle = fn item ->
      {mode, gate} =
        Agent.get_and_update(ctx.probe, fn p ->
          {gate, gates} = Map.pop(p.gates, role)

          {{p.mode, gate},
           %{
             p
             | gates: gates,
               calls: [{role, item.sequence, item.idempotency_key, item.payload} | p.calls]
           }}
        end)

      if gate do
        {driver, ref} = gate
        send(driver, {:in_handler, ref, self()})

        receive do
          {:allow, ^ref} -> :ok
        after
          3_000 -> exit(:handler_barrier)
        end
      end

      case mode do
        :skip -> {:skip, :later}
        :mixed when rem(item.sequence, 2) == 1 -> {:skip, :later}
        :raise -> raise ArgumentError
        :invalid -> :unexpected
        :exit -> exit(:fixture)
        _ -> :done
      end
    end

    child(
      ctx.dyn,
      {Relay,
       [store: ctx.store, stream: @relay_stream, handle: handle, limit: 2, interval_ms: interval]}
    )
  end

  defp relay_step(ctx, m, :append) do
    n = m.head + 1

    relay_expect(
      :append,
      {:committed, n},
      Writer.append(ctx.writer, [{"event", 1, "record"}], [{"jobs", "offer-#{n}"}])
    )

    %{m | head: n, pending: m.pending ++ [n]}
  end

  defp relay_step(ctx, m, mode) when mode in [:done, :skip, :mixed, :raise, :invalid, :exit] do
    Agent.update(ctx.probe, &%{&1 | mode: mode})
    %{m | mode: mode}
  end

  defp relay_step(ctx, m, op) when op in [:fail_ack, :lost_ack] do
    fault = if op == :lost_ack, do: :reply_loss, else: :unavailable
    Memory.fault(ctx.store, :ack, fault)
    %{m | fault: op}
  end

  defp relay_step(ctx, m, :stop) do
    if m.running, do: GenServer.stop(primary(ctx))
    %{m | running: false}
  end

  defp relay_step(ctx, m, :restart) do
    m = relay_step(ctx, m, :stop)
    start_primary(ctx)
    %{m | running: true}
  end

  defp relay_step(_, %{running: false} = m, _), do: m

  defp relay_step(ctx, m, :fail_read) do
    Memory.fault(ctx.store, :pending, :unavailable)
    relay_expect(:failed_read, {:error, :unavailable}, Relay.run_once(primary(ctx)))
    m
  end

  defp relay_step(ctx, m, op) when op in [:run, :tick] do
    page = Enum.take(m.pending, 2)
    {report, next} = predict_pass(m, page, m.mode)

    if op == :tick do
      pid = primary(ctx)
      send(pid, :tick)
      :sys.get_state(pid)
    else
      check_report(report, Relay.run_once(primary(ctx)))
    end

    %{next | calls: m.calls ++ Enum.map(page, &call_for(:main, &1))}
  end

  defp relay_step(_, %{pending: []} = m, _), do: m

  defp relay_step(ctx, m, op) when op in [:crash, :timer_crash] do
    [n | _] = m.pending
    role = if op == :crash, do: :main, else: :timer
    ref = gate_relay(ctx, role)

    {pid, task} =
      if role == :main do
        pid = primary(ctx)
        {pid, pass_task(ctx, pid)}
      else
        {start_relay(ctx, :timer, 5), nil}
      end

    reached_gate(pid, ref)
    held = %{m | calls: m.calls ++ [call_for(role, n)]}
    observe_relay(ctx, held)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^pid, :killed} -> :ok
    after
      1_000 -> relay_expect(:crash, :killed, :timeout)
    end

    if task, do: relay_expect(:aborted_pass, :relay_exit, Task.await(task))
    %{held | running: role != :main}
  end

  defp relay_step(ctx, m, race) when race in [:race_ab, :race_ba] do
    peer = start_relay(ctx, :peer, :manual)
    participants = [{:main, primary(ctx)}, {:peer, peer}]
    [first, second] = if race == :race_ab, do: participants, else: Enum.reverse(participants)
    Agent.update(ctx.probe, &%{&1 | mode: :done})
    page = Enum.take(m.pending, 2)
    [n | tail] = page

    try do
      {first_role, first_pid, first_ref, first_task} = hold_pass(ctx, first)
      {second_role, second_pid, second_ref, second_task} = hold_pass(ctx, second)
      calls = m.calls ++ [call_for(first_role, n), call_for(second_role, n)]
      observe_relay(ctx, %{m | calls: calls})
      {expected, after_first} = predict_pass(m, page, :done)
      send(first_pid, {:allow, first_ref})
      check_report(expected, Task.await(first_task))
      calls = calls ++ Enum.map(tail, &call_for(first_role, &1))
      observe_relay(ctx, %{after_first | calls: calls})
      {expected, after_second} = predict_pass(after_first, page, :done)
      send(second_pid, {:allow, second_ref})
      check_report(expected, Task.await(second_task))
      %{after_second | calls: calls ++ Enum.map(tail, &call_for(second_role, &1))}
    after
      if Process.alive?(peer), do: Process.exit(peer, :kill)
      Agent.update(ctx.probe, &%{&1 | mode: m.mode})
    end
  end

  defp gate_relay(ctx, role) do
    driver = self()
    ref = make_ref()
    Agent.update(ctx.probe, &put_in(&1.gates[role], {driver, ref}))
    ref
  end

  defp reached_gate(pid, ref) do
    receive do
      {:in_handler, ^ref, ^pid} -> :ok
    after
      1_000 -> relay_expect(:handler_barrier, :entered, :timeout)
    end
  end

  defp pass_task(ctx, pid) do
    Task.Supervisor.async_nolink(ctx.supervisor, fn ->
      try do
        Relay.run_once(pid, 4_000)
      catch
        :exit, _ -> :relay_exit
      end
    end)
  end

  defp hold_pass(ctx, {role, pid}) do
    ref = gate_relay(ctx, role)
    task = pass_task(ctx, pid)
    reached_gate(pid, ref)
    {role, pid, ref, task}
  end

  defp predict_pass(m, page, mode) do
    Enum.reduce(page, {%{acked: [], skipped: []}, m}, fn n, {pass, state} ->
      handler =
        case mode do
          :skip -> {:skip, :later}
          :mixed when rem(n, 2) == 1 -> {:skip, :later}
          :raise -> {:skip, {:exception, ArgumentError}}
          :exit -> {:skip, {:caught, :exit}}
          :invalid -> {:skip, {:invalid_handle_result, :unexpected}}
          _ -> :done
        end

      {result, next} =
        case {handler, state.fault, n in state.pending} do
          {{:skip, reason}, _, _} ->
            {{:skipped, reason}, state}

          {:done, :fail_ack, _} ->
            {{:skipped, {:ack, :unknown}}, %{state | fault: nil}}

          {:done, :lost_ack, _} ->
            {{:skipped, {:ack, :unknown}},
             %{state | fault: nil, pending: List.delete(state.pending, n)}}

          {:done, nil, true} ->
            {:acked, %{state | pending: List.delete(state.pending, n)}}

          {:done, nil, false} ->
            {{:skipped, {:ack, {:conflict, %{expected: n, observed: :unknown}}}}, state}
        end

      pass =
        case result do
          :acked -> %{pass | acked: pass.acked ++ [relay_key(n)]}
          {:skipped, reason} -> %{pass | skipped: pass.skipped ++ [{relay_key(n), reason}]}
        end

      {pass, next}
    end)
  end

  defp check_report(expected, {:ok, %{acked: acked, skipped: skipped}}) do
    normalized =
      for entry <- skipped do
        case entry do
          {key, {:ack, {:indeterminate, %{cause: :unavailable, nonce: nonce} = info}}} ->
            relay_expect(:ack_nonce, true, match?(<<_::128>>, nonce))
            receipt = Elzoo.DurableLog.Codec.ack_receipt(key, nonce)

            relay_expect(
              :ack_evidence,
              Map.take(receipt, [:operation, :stream, :expected, :target, :digest]),
              Map.take(info, [:operation, :stream, :expected, :target, :digest])
            )

            {key, {:ack, :unknown}}

          _ ->
            entry
        end
      end

    relay_expect(:pass_report, expected, %{acked: acked, skipped: normalized})
  end

  defp check_report(expected, other), do: relay_expect(:pass_result, {:ok, expected}, other)

  defp observe_relay(ctx, m) do
    relay_expect(:primary_lifetime, m.running, Process.alive?(primary(ctx)))
    {:ok, head} = Memory.head(ctx.store, @relay_stream)
    relay_expect(:committed_head, m.head, head.revision)
    {:ok, items} = Elzoo.Outbox.pending(ctx.store, @relay_stream, 64)
    observed = Enum.map(items, &{&1.sequence, &1.idempotency_key, &1.payload})
    wanted = Enum.map(m.pending, &{&1, relay_key(&1), "offer-#{&1}"})
    relay_expect(:pending_offers, wanted, observed)
    relay_expect(:handler_calls, m.calls, Agent.get(ctx.probe, &Enum.reverse(&1.calls)))
  end

  defp memory_with_items(n) do
    {:ok, pid} = Memory.start_link(fold: @fold, limits: @limits)
    store = Memory.store(pid)
    {:ok, w} = Writer.start_link(store: store, stream: "jobs/r", fold: @fold, limits: @limits)

    for i <- 1..n,
        do: {:committed, ^i} = Writer.append(w, [{"event", 1, "e"}], [{"jobs", "item-#{i}"}])

    GenServer.stop(w)
    store
  end

  test "relay acks :done items, keeps skipped items pending and continues within the page" do
    store = memory_with_items(4)
    seen = :ets.new(:seen, [:public, :bag])

    handle = fn item ->
      :ets.insert(seen, {:offered, item.payload})

      case item.payload do
        "item-1" -> {:skip, :stuck}
        "item-2" -> raise "boom"
        _ -> :done
      end
    end

    {:ok, relay} =
      Relay.start_link(
        store: store,
        stream: "jobs/r",
        handle: handle,
        limit: 10,
        interval_ms: :manual
      )

    {:ok, pass} = Relay.run_once(relay)
    assert pass.acked == ["jobs/r/3/1", "jobs/r/4/1"]
    assert pass.skipped == [{"jobs/r/1/1", :stuck}, {"jobs/r/2/1", {:exception, RuntimeError}}]
    {:ok, pending} = Elzoo.Outbox.pending(store, "jobs/r", 10)
    assert Enum.map(pending, & &1.payload) == ["item-1", "item-2"]
    # at-least-once: the next pass offers the still-pending items again
    {:ok, again} = Relay.run_once(relay)
    assert again.acked == [] and length(again.skipped) == 2
  end

  test "stated limit: a full page of permanently skipped items blocks later items" do
    store = memory_with_items(3)

    handle = fn item ->
      if item.payload in ["item-1", "item-2"], do: {:skip, :stuck}, else: :done
    end

    {:ok, relay} =
      Relay.start_link(
        store: store,
        stream: "jobs/r",
        handle: handle,
        limit: 2,
        interval_ms: :manual
      )

    {:ok, pass} = Relay.run_once(relay)
    assert pass.acked == [] and length(pass.skipped) == 2
    {:ok, pending} = Elzoo.Outbox.pending(store, "jobs/r", 10)
    assert "item-3" in Enum.map(pending, & &1.payload)
  end

  test "relay start options are validated" do
    Process.flag(:trap_exit, true)

    assert {:error, :invalid_options} =
             Relay.start_link(store: nil, stream: "s", handle: :no, interval_ms: :manual)
  end

  test "relay refuses dead_letter_reasons without a dead_letter sink at start" do
    Process.flag(:trap_exit, true)
    store = memory_with_items(1)
    opts = [store: store, stream: "jobs/r", handle: fn _ -> :done end, interval_ms: :manual]

    assert {:error, :invalid_options} =
             Relay.start_link(opts ++ [dead_letter_reasons: [:malformed]])

    assert {:ok, _} = Relay.start_link(opts ++ [dead_letter_reasons: []])
  end

  test "relay stays up when a message it does not know reaches it: a late reply left by handle, or any stray term" do
    store = memory_with_items(1)
    parent = self()

    # handle runs in the Relay process. A reply it stopped waiting for arrives
    # in the Relay's mailbox after the pass.
    handle = fn _item ->
      relay = self()
      ref = make_ref()

      spawn(fn ->
        receive do
          :go -> send(relay, {ref, :late_reply})
        end

        send(parent, :late_reply_sent)
      end)
      |> then(&send(parent, {:helper, &1}))

      :done
    end

    {:ok, relay} =
      Relay.start_link(store: store, stream: "jobs/r", handle: handle, interval_ms: :manual)

    Process.unlink(relay)
    monitor = Process.monitor(relay)
    assert {:ok, %{acked: ["jobs/r/1/1"]}} = Relay.run_once(relay)
    assert_received {:helper, helper}
    send(helper, :go)
    assert_receive :late_reply_sent, 1_000
    send(relay, :stray)
    send(relay, {:DOWN, make_ref(), :process, self(), :normal})

    assert {:ok, %{acked: [], skipped: [], dead_lettered: []}} = Relay.run_once(relay)
    refute_received {:DOWN, ^monitor, :process, _, _}
    GenServer.stop(relay)
  end

  test "relay without a dead_letter sink keeps a {:dead_letter, reason} item pending, never acks it" do
    store = memory_with_items(2)

    handle = fn item ->
      if item.payload == "item-1", do: {:dead_letter, :poison}, else: :done
    end

    {:ok, relay} =
      Relay.start_link(store: store, stream: "jobs/r", handle: handle, interval_ms: :manual)

    assert {:ok, pass} = Relay.run_once(relay)
    assert pass.acked == ["jobs/r/2/1"]
    assert pass.dead_lettered == []
    assert pass.skipped == [{"jobs/r/1/1", {:dead_letter, :no_dead_letter_sink}}]
    {:ok, pending} = Elzoo.Outbox.pending(store, "jobs/r", 10)
    assert Enum.map(pending, & &1.payload) == ["item-1"]
  end

  @admission_commands [:enqueue, :switch_queue, :switch_key, :cancel, :read, :foreign, :extra]
  @admission_races for outcome <- [:commit, :rollback, :crash],
                       first <- [:a, :b],
                       do: {String.to_atom("#{outcome}_#{first}"), {outcome, first}}
  @queues ["jobs_a", "jobs_b"]
  @job_keys ["first", "second"]

  @tag :job_admission_history
  @tag timeout: 120_000
  test "ELZ-610 persisted job identities agree with real admission and cancellation histories",
       ctx do
    oban = oban(ctx, JobsAdmission)
    supervisor = start_supervised!(Task.Supervisor)
    seed = String.to_integer(System.get_env("ELZOO_JOBS_SEED", "610"))
    :rand.seed(:exsss, {610, seed, 1})
    events = @admission_commands ++ Keyword.keys(@admission_races)
    {count, depth} = if System.get_env("ELZOO_JOBS_SOAK") == "1", do: {20, 16}, else: {6, 6}

    histories =
      case System.get_env("ELZOO_JOBS_REPLAY") do
        nil ->
          pairs = for a <- @admission_commands, b <- @admission_commands, do: [a, b]
          core = [:enqueue, :switch_queue, :cancel]
          triples = for a <- core, b <- core, c <- core, do: [a, b, c]
          races = for {race, _} <- @admission_races, do: [race]

          directed = [
            [:enqueue, :cancel, :enqueue],
            [:enqueue, :switch_key, :enqueue, :switch_key, :cancel],
            [:foreign, :enqueue, :cancel],
            [:enqueue, :extra, :cancel],
            [:enqueue, :switch_queue, :enqueue, :switch_queue, :enqueue],
            [:enqueue, :cancel, :rollback_b]
          ]

          random = for _ <- 1..count, do: for(_ <- 1..depth, do: Enum.random(events))
          Enum.map(@admission_commands, &[&1]) ++ pairs ++ triples ++ races ++ directed ++ random

        replay ->
          [
            Enum.map(String.split(replay, ",", trim: true), fn word ->
              Enum.find(events, &(Atom.to_string(&1) == word)) ||
                flunk("unknown admission event #{word}")
            end)
          ]
      end

    started = System.monotonic_time(:millisecond)
    trial = fn trace -> admission_trial(supervisor, oban, ctx.prefix, trace) end

    for trace <- histories do
      case trial.(trace) do
        :ok ->
          :ok

        {:failure, tag, expected, actual} ->
          candidate = shrink_admission(trace, tag, trial)

          {minimal, expected, actual} =
            case trial.(candidate) do
              {:failure, ^tag, wanted, observed} -> {candidate, wanted, observed}
              _ -> {trace, expected, {:intermittent, actual}}
            end

          flunk(
            "seed=#{seed} invariant=#{inspect(tag)} minimal=#{inspect(minimal)} expected=#{inspect(expected, limit: 12)} observed=#{inspect(actual, limit: 12)}\n" <>
              "ELZOO_JOBS_SEED=#{seed} ELZOO_JOBS_REPLAY=#{Enum.join(minimal, ",")} mix test --only job_admission_history pieces/integration/jobs/test/elzoo/jobs_test.exs"
          )
      end
    end

    IO.puts(
      "ELZOO job admission histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - started}"
    )
  end

  defp shrink_admission(trace, tag, trial) do
    shorter =
      Enum.find_value(Enum.with_index(trace), fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failure, ^tag, _, _}, trial.(candidate)), do: candidate
      end)

    if shorter, do: shrink_admission(shorter, tag, trial), else: trace
  end

  defp job_expect(_, same, same), do: :ok
  defp job_expect(tag, expected, actual), do: throw({:failure, tag, expected, actual})

  defp admission_trial(supervisor, oban, prefix, trace) do
    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        try do
          # Reset the isolated schema on every candidate, including minimized replays.
          TestRepo.query!(
            "TRUNCATE #{prefix}.oban_jobs, #{prefix}.elzoo_job_completions RESTART IDENTITY",
            [],
            log: false
          )

          start = %{rows: %{}, queue: hd(@queues), key: hd(@job_keys)}
          observe_admission(oban, prefix, start)

          Enum.reduce(trace, start, fn event, model ->
            next = step_admission(event, oban, prefix, model)
            observe_admission(oban, prefix, next)
            next
          end)

          :ok
        rescue
          e ->
            [{mod, fun, _, _} | _] = __STACKTRACE__
            {:failure, {:exception, mod, fun, e.__struct__}, :returned, :raised}
        catch
          {:failure, _, _, _} = failure -> failure
          :exit, reason when is_atom(reason) -> {:failure, {:caller_exit, reason}, :returned, :exit}
        end
      end)

    case Task.yield(task, 15_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} when is_atom(reason) -> {:failure, {:caller_exit, reason}, :returned, :exit}
      {:exit, _} -> {:failure, :caller_exit, :returned, :exit}
      nil -> {:failure, :caller_timeout, :returned, :timeout}
    end
  end

  defp other([first, second], first), do: second
  defp other([first, _], _), do: first
  defp step_admission(:switch_queue, _, _, m), do: %{m | queue: other(@queues, m.queue)}
  defp step_admission(:switch_key, _, _, m), do: %{m | key: other(@job_keys, m.key)}
  defp step_admission(:read, _, _, m), do: m

  defp step_admission(:enqueue, oban, _, m), do: bind_admission(m, enqueue_job(oban, m))

  defp step_admission(:cancel, oban, _, m) do
    active = for {id, "available"} <- keyed_rows(m, m.queue, m.key), do: id
    job_expect(:cancel_count, {:ok, length(active)}, Jobs.cancel(oban, m.queue, m.key))
    Enum.reduce(active, m, fn id, acc -> put_in(acc.rows[id].state, "cancelled") end)
  end

  defp step_admission(:extra, oban, _, m), do: physical_job(m, oban, Worker, m.queue)

  defp step_admission(:foreign, oban, _, m) do
    # One foreign worker in the addressed queue and one otherwise matching worker
    # in a different physical queue. Both have args for the addressed logical key.
    m
    |> physical_job(oban, ForeignWorker, m.queue)
    |> physical_job(oban, Worker, other(@queues, m.queue))
  end

  defp step_admission(race, oban, prefix, m) do
    {outcome, first} = Keyword.fetch!(@admission_races, race)
    race_admission(oban, prefix, m, outcome, first)
  end

  defp enqueue_job(oban, m), do: Jobs.enqueue(oban, Jobs.changeset(m.queue, m.key, 3))

  defp logical_row(m, worker, queue),
    do: %{
      worker: Oban.Worker.to_string(worker),
      queue: queue,
      arg_queue: m.queue,
      key: m.key,
      state: "available"
    }

  defp insert_model_row(m, id, row) do
    job_expect(:new_id, true, is_integer(id) and id > 0 and not Map.has_key?(m.rows, id))
    put_in(m.rows[id], row)
  end

  defp physical_job(m, oban, worker, queue) do
    args = %{"v" => 1, "queue" => m.queue, "job_key" => m.key}
    {:ok, %Oban.Job{id: id}} = Oban.insert(oban, worker.new(args, queue: queue))
    insert_model_row(m, id, logical_row(m, worker, queue))
  end

  defp bind_admission(m, {:ok, id}) do
    case keyed_rows(m, m.queue, m.key) do
      [] ->
        insert_model_row(m, id, logical_row(m, Worker, m.queue))

      existing ->
        job_expect(:persisted_identity, true, Enum.any?(existing, fn {known, _} -> known == id end))
        m
    end
  end

  defp bind_admission(_, reply), do: job_expect(:admission_result, :persisted_id, reply)

  defp keyed_rows(m, queue, key) do
    worker = Oban.Worker.to_string(Worker)

    for {id, row} <- m.rows,
        row.worker == worker and row.queue == queue and row.arg_queue == queue and row.key == key,
        do: {id, row.state}
  end

  defp observe_admission(oban, prefix, m) do
    sql =
      "SELECT id, worker, queue, args->>'queue', args->>'job_key', state::text FROM #{prefix}.oban_jobs ORDER BY id"

    rows = TestRepo.query!(sql, [], log: false).rows
    expected = for {id, r} <- m.rows, do: [id, r.worker, r.queue, r.arg_queue, r.key, r.state]
    job_expect(:committed_rows, Enum.sort(expected), rows)

    for q <- @queues, k <- @job_keys do
      rows = Enum.sort(keyed_rows(m, q, k))
      job_expect(:ordered_keyed_states, {:ok, rows}, Jobs.states(oban, q, k))
      state = Jobs.state(oban, q, k)
      allowed = if rows == [], do: [{:ok, :absent}], else: Enum.map(rows, &{:ok, &1})
      unless state in allowed, do: job_expect(:keyed_state, allowed, state)
    end

    for {id, r} <- m.rows,
        do: job_expect(:state_by_id, {:ok, {id, r.state}}, Jobs.state_by_id(oban, id))

    job_expect(:absent_id, {:ok, :absent}, Jobs.state_by_id(oban, -1))
  end

  defp backend_id,
    do: TestRepo.query!("SELECT pg_backend_pid()", [], log: false).rows |> hd() |> hd()

  defp race_admission(oban, prefix, m, outcome, first) do
    parent = self()
    token = make_ref()
    # Create both participants first. Their identities stay fixed when the
    # driver's chosen ordering changes. A driver exit rolls back a held write.
    actors =
      for name <- [:a, :b], into: %{} do
        {pid, monitor} =
          spawn_monitor(fn ->
            guardian = Process.monitor(parent)

            receive do
              {^token, role} ->
                reply =
                  TestRepo.transaction(fn ->
                    backend = backend_id()
                    admission = enqueue_job(oban, m)
                    send(parent, {token, name, :entered, backend, admission})

                    if role == :hold do
                      receive do
                        {^token, :commit} -> :ok
                        {^token, :rollback} -> TestRepo.rollback(:probe)
                        {:DOWN, ^guardian, :process, ^parent, _} -> TestRepo.rollback(:driver_exit)
                      after
                        5_000 -> TestRepo.rollback(:driver_timeout)
                      end
                    end
                  end)

                send(parent, {token, name, :finished, reply})

              {:DOWN, ^guardian, :process, ^parent, _} ->
                :ok
            end
          end)

        {name, {pid, monitor}}
      end

    second = other([:a, :b], first)
    {holder, hold_ref} = actors[first]
    {contender, _} = actors[second]

    try do
      send(holder, {token, :hold})
      {held_backend, held_reply} = admission_message(token, first, :entered)
      prospective = bind_admission(m, held_reply)
      observe_admission(oban, prefix, m)
      send(contender, {token, :contend})
      {other_backend, reply} = admission_message(token, second, :entered)
      job_expect(:independent_connections, false, other_backend == held_backend)
      job_expect(:unique_lock_retry, contender_reply(m), reply)
      job_expect(:contender_finished, {:ok, nil}, admission_message(token, second, :finished))
      observe_admission(oban, prefix, m)

      case outcome do
        :crash ->
          Process.exit(holder, :kill)

          receive do
            {:DOWN, ^hold_ref, :process, ^holder, :killed} -> :ok
          after
            5_000 -> job_expect(:holder_exit, :killed, :timeout)
          end

          await_transaction_end(held_backend, System.monotonic_time(:millisecond) + 5_000)

        action ->
          send(holder, {token, action})
          expected = if action == :commit, do: {:ok, :ok}, else: {:error, :probe}
          job_expect(:holder_finished, expected, admission_message(token, first, :finished))
      end

      settled = if outcome == :commit, do: prospective, else: m
      observe_admission(oban, prefix, settled)
      bind_admission(settled, enqueue_job(oban, settled))
    after
      for {_, {pid, monitor}} <- actors do
        if Process.alive?(pid), do: Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  # A key with a terminal fact in elzoo_job_completions is answered from that
  # ledger (the newest fact) before Oban's unique lock is taken, so a contender
  # gets the persisted id instead of {:retry, :unique_lock_held}.
  defp contender_reply(m) do
    facts =
      for {id, state} <- keyed_rows(m, m.queue, m.key),
          state in ~w(completed discarded cancelled),
          do: id

    if facts == [], do: {:retry, :unique_lock_held}, else: {:ok, Enum.max(facts)}
  end

  defp admission_message(token, name, phase) do
    receive do
      {^token, ^name, ^phase, backend, reply} -> {backend, reply}
      {^token, ^name, ^phase, reply} -> reply
    after
      5_000 -> throw({:failure, {:barrier, name, phase}, :arrived, :timeout})
    end
  end

  defp await_transaction_end(backend, deadline) do
    sql =
      "SELECT EXISTS(SELECT FROM pg_stat_activity WHERE pid = $1 AND xact_start IS NOT NULL AND pid <> pg_backend_pid())"

    case TestRepo.query!(sql, [backend], log: false).rows do
      [[false]] ->
        :ok

      [[true]] ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: job_expect(:transaction_cleanup, :ended, :open)

        Process.sleep(2)
        await_transaction_end(backend, deadline)
    end
  end

  test "durable completion facts survive oban_jobs pruning while vanished non-terminal rows stay :absent",
       ctx do
    o = oban(ctx, JobsPruned)
    {:ok, done_id} = Jobs.enqueue(o, Jobs.changeset("q", "done", 3))
    {:ok, live_id} = Jobs.enqueue(o, Jobs.changeset("q", "live", 3))

    # Transition done_id to completed and simulate Oban.Plugins.Pruner deleting both rows.
    TestRepo.query!(
      "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
      [done_id],
      log: false
    )

    TestRepo.query!(
      "DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = ANY($1)",
      [[done_id, live_id]],
      log: false
    )

    assert Jobs.state_by_id(o, done_id) == {:ok, {done_id, "completed"}}
    assert Jobs.state(o, "q", "done") == {:ok, {done_id, "completed"}}
    assert Jobs.states(o, "q", "done") == {:ok, [{done_id, "completed"}]}

    # A row deleted before reaching any terminal state stays :absent (fail closed).
    assert Jobs.state_by_id(o, live_id) == {:ok, :absent}
    assert Jobs.state(o, "q", "live") == {:ok, :absent}
    assert Jobs.states(o, "q", "live") == {:ok, []}

    # prune_completions/2 removes aged completion facts without touching recent ones.
    assert Jobs.prune_completions(o, 0) == {:error, :invalid_argument}
    assert Jobs.prune_completions(o, 60) == {:ok, 0}

    TestRepo.query!(
      "UPDATE #{ctx.prefix}.elzoo_job_completions SET recorded_at = now() - interval '2 hours' WHERE job_id = $1",
      [done_id],
      log: false
    )

    assert Jobs.prune_completions(o, 3_600) == {:ok, 1}
    assert Jobs.state_by_id(o, done_id) == {:ok, :absent}
  end

  test "a pruned terminal job keeps its key: enqueue answers the completed id and inserts nothing until prune_completions/2",
       ctx do
    o = oban(ctx, JobsPrunedEnqueue)
    {:ok, done_id} = Jobs.enqueue(o, Jobs.changeset("q", "done", 3))
    {:ok, gone_id} = Jobs.enqueue(o, Jobs.changeset("q", "gone", 3))

    # done_id completes, then Oban.Plugins.Pruner (simulated) deletes the finished row.
    TestRepo.query!(
      "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
      [done_id],
      log: false
    )

    TestRepo.query!("DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = ANY($1)", [[done_id, gone_id]],
      log: false
    )

    parent = self()
    handler_id = {__MODULE__, :insert_job, make_ref()}

    :telemetry.attach(
      handler_id,
      [:oban, :engine, :insert_job, :start],
      fn _, _, _, _ -> send(parent, :insert_attempted) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # The ledger answers without an Oban insert attempt.
    assert Jobs.enqueue(o, Jobs.changeset("q", "done", 3)) == {:ok, done_id}
    refute_received :insert_attempted
    assert oban_ids(ctx) == []

    # A row deleted before any terminal state left no fact: the key is inserted again.
    assert {:ok, again} = Jobs.enqueue(o, Jobs.changeset("q", "gone", 3))
    assert again != gone_id
    assert_received :insert_attempted

    # Uniqueness after pruning lasts only while elzoo_job_completions keeps the row.
    TestRepo.query!(
      "UPDATE #{ctx.prefix}.elzoo_job_completions SET recorded_at = now() - interval '2 hours' WHERE job_id = $1",
      [done_id],
      log: false
    )

    assert Jobs.prune_completions(o, 3_600) == {:ok, 1}
    assert {:ok, new_id} = Jobs.enqueue(o, Jobs.changeset("q", "done", 3))
    assert new_id != done_id
  end

  test "a completion committed and pruned between the ledger lookup and the insert answers the completed id; a caller's transaction still commits",
       ctx do
    o = oban(ctx, JobsPruneRace)

    for nested? <- [false, true] do
      key = "raced-#{nested?}"
      {:ok, first} = Jobs.enqueue(o, Jobs.changeset("q", key, 3))
      parent = self()
      handler_id = {__MODULE__, :race, make_ref()}

      # Oban emits [:oban, :engine, :insert_job, :start] in the caller after the
      # ledger lookup and before its unique query: another connection completes
      # and prunes the first job there.
      :telemetry.attach(
        handler_id,
        [:oban, :engine, :insert_job, :start],
        fn _, _, %{changeset: changeset}, _ ->
          if Ecto.Changeset.get_field(changeset, :args)["job_key"] == key do
            Task.async(fn ->
              TestRepo.query!(
                "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
                [first],
                log: false
              )

              TestRepo.query!("DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = $1", [first],
                log: false
              )
            end)
            |> Task.await(30_000)

            send(parent, :raced)
          end
        end,
        nil
      )

      try do
        if nested? do
          assert {:ok, {{:ok, other}, {:ok, ^first}}} =
                   TestRepo.transaction(fn ->
                     other = Jobs.enqueue(o, Jobs.changeset("q", "beside-#{key}", 3))
                     {other, Jobs.enqueue(o, Jobs.changeset("q", key, 3))}
                   end)

          # The caller's own write in the same transaction committed.
          assert Jobs.state_by_id(o, other) == {:ok, {other, "available"}}
          assert oban_ids(ctx) == [other]
        else
          assert Jobs.enqueue(o, Jobs.changeset("q", key, 3)) == {:ok, first}
          assert oban_ids(ctx) == []
        end
      after
        :telemetry.detach(handler_id)
      end

      assert_received :raced
      assert Jobs.states(o, "q", key) == {:ok, [{first, "completed"}]}
      TestRepo.query!("DELETE FROM #{ctx.prefix}.oban_jobs", [], log: false)
    end
  end

  test "a changeset inserting a terminal job bypasses the ledger: plain Oban.insert", ctx do
    o = oban(ctx, JobsTerminalInsert)
    {:ok, done_id} = Jobs.enqueue(o, Jobs.changeset("q", "term", 3))

    TestRepo.query!(
      "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
      [done_id],
      log: false
    )

    TestRepo.query!("DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = $1", [done_id], log: false)

    terminal =
      Worker.new(%{"v" => 1, "queue" => "q", "job_key" => "term"}, queue: "q")
      |> Ecto.Changeset.put_change(:state, "completed")

    assert {:ok, id} = Jobs.enqueue(o, terminal)
    assert id != done_id
    assert Jobs.states(o, "q", "term") == {:ok, [{done_id, "completed"}, {id, "completed"}]}
  end

  test "Oban.Notifiers.Postgres with a prefix over 51 bytes refuses an insert before Oban is called; 51 bytes or insert_trigger: false enqueue" do
    postgres_notifier_repo_env!()
    long = notifier_schema!(52)
    edge = notifier_schema!(51)
    pg_oban = &postgres_notifier_oban!/3

    o = pg_oban.(JobsLongChannel, long, [])
    count = fn prefix -> TestRepo.query!("SELECT count(*) FROM #{prefix}.oban_jobs").rows end

    for cs <- [Jobs.changeset("q", "long", 3), ForeignWorker.new(%{}, queue: "q")] do
      assert Jobs.enqueue(o, cs) == {:error, :notifier_channel_too_long}
    end

    # A caller's transaction around the refused enqueue stays usable and commits.
    assert {:ok, [[1]]} =
             TestRepo.transaction(fn ->
               assert Jobs.enqueue(o, Jobs.changeset("q", "long", 3)) ==
                        {:error, :notifier_channel_too_long}

               TestRepo.query!("SELECT 1").rows
             end)

    assert count.(long) == [[0]]

    # Boundary: 51 bytes fits the 63-byte channel; without insert_trigger no notify is sent.
    o51 = pg_oban.(JobsEdgeChannel, edge, [])
    quiet = pg_oban.(JobsLongQuiet, long, insert_trigger: false)

    for {oban, prefix} <- [{o51, edge}, {quiet, long}] do
      assert {:ok, {{:ok, id}, [[1]]}} =
               TestRepo.transaction(fn ->
                 {Jobs.enqueue(oban, Jobs.changeset("q", "fits", 3)),
                  TestRepo.query!("SELECT 1").rows}
               end)

      assert Jobs.state(oban, "q", "fits") == {:ok, {id, "available"}}
      assert {:ok, _} = Jobs.enqueue(oban, ForeignWorker.new(%{}, queue: "q"))
      assert count.(prefix) == [[2]]
    end
  end

  test "Oban.Notifiers.Postgres with a prefix over 51 bytes still answers a retained completion; a new key is refused" do
    postgres_notifier_repo_env!()
    long = notifier_schema!(52)
    o = postgres_notifier_oban!(JobsLongReplay, long, [])

    TestRepo.query!(
      "INSERT INTO #{long}.elzoo_job_completions (job_id, queue, job_key, state) VALUES (42, 'q', 'done', 'completed')",
      [],
      log: false
    )

    count = fn -> TestRepo.query!("SELECT count(*) FROM #{long}.oban_jobs").rows end

    # The replay is answered from the ledger: no insert, so no notification.
    assert Jobs.enqueue(o, Jobs.changeset("q", "done", 3)) == {:ok, 42}

    assert {:ok, {{:ok, 42}, [[1]]}} =
             TestRepo.transaction(fn ->
               {Jobs.enqueue(o, Jobs.changeset("q", "done", 3)), TestRepo.query!("SELECT 1").rows}
             end)

    # A ledger miss is refused after the lookup; the caller's transaction stays usable.
    assert {:ok, {{:error, :notifier_channel_too_long}, [[1]]}} =
             TestRepo.transaction(fn ->
               {Jobs.enqueue(o, Jobs.changeset("q", "new", 3)), TestRepo.query!("SELECT 1").rows}
             end)

    assert Jobs.enqueue(o, Jobs.changeset("q", "new", 3)) == {:error, :notifier_channel_too_long}
    assert count.() == [[0]]
  end

  # The Postgres notifier's own LISTEN connection reads the Repo config.
  defp postgres_notifier_repo_env! do
    repo_env = Application.get_env(:elzoo, TestRepo)
    Application.put_env(:elzoo, TestRepo, Keyword.put(repo_env || [], :url, TestHelper.url!()))

    on_exit(fn ->
      if repo_env,
        do: Application.put_env(:elzoo, TestRepo, repo_env),
        else: Application.delete_env(:elzoo, TestRepo)
    end)
  end

  defp postgres_notifier_oban!(name, prefix, opts) do
    start_supervised!(
      {Oban,
       TestHelper.oban_opts(name, prefix, [])
       |> Keyword.merge([notifier: Oban.Notifiers.Postgres, peer: false] ++ opts)},
      id: name
    ) && name
  end

  defp notifier_schema!(bytes) do
    hex = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    prefix = binary_part("elzoo_jobs_" <> hex, 0, bytes)
    TestRepo.query!("CREATE SCHEMA #{prefix}", [], log: false)
    on_exit(fn -> TestHelper.drop!(prefix) end)
    :ok = Ecto.Migrator.up(TestRepo, 1, Elzoo.Jobs.TestMigration, prefix: prefix, log: false)
    prefix
  end

  defp oban_ids(ctx) do
    %{rows: rows} =
      TestRepo.query!("SELECT id FROM #{ctx.prefix}.oban_jobs ORDER BY id", [], log: false)

    List.flatten(rows)
  end

  test "Wave 4: completion trigger ignores NULL job_key and foreign-queue mismatches, backfills pre-existing terminal rows, and missing table stays transaction-safe",
       ctx do
    o = oban(ctx, JobsTriggerHardening)

    # 1. A job with {"job_key": null} must not abort Oban state transitions.
    {:ok, %{rows: [[null_id]]}} =
      TestRepo.query(
        """
        INSERT INTO #{ctx.prefix}.oban_jobs (state, queue, worker, args)
        VALUES ('available', 'q', $1, '{"job_key": null, "queue": "q"}'::jsonb)
        RETURNING id
        """,
        [Oban.Worker.to_string(Worker)],
        log: false
      )

    assert {:ok, _} =
             TestRepo.query(
               "UPDATE #{ctx.prefix}.oban_jobs SET state = 'cancelled' WHERE id = $1",
               [null_id],
               log: false
             )

    # 2. A job whose args->>'queue' disagrees with NEW.queue must not leak into elzoo_job_completions.
    {:ok, %{rows: [[foreign_id]]}} =
      TestRepo.query(
        """
        INSERT INTO #{ctx.prefix}.oban_jobs (state, queue, worker, args)
        VALUES ('available', 'q', $1, '{"job_key": "k-foreign", "queue": "other_q"}'::jsonb)
        RETURNING id
        """,
        [Oban.Worker.to_string(Worker)],
        log: false
      )

    assert {:ok, _} =
             TestRepo.query(
               "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
               [foreign_id],
               log: false
             )

    TestRepo.query!(
      "DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = $1",
      [foreign_id],
      log: false
    )

    assert Jobs.state(o, "q", "k-foreign") == {:ok, :absent}
    assert Jobs.state_by_id(o, foreign_id) == {:ok, :absent}

    # 3. Uninstall completions, create a pre-existing terminal row and a live row,
    #    verify transaction-safe lookup without the completions table (like KnowledgeIngest),
    #    then reinstall completions and verify pre-existing terminal row is backfilled!
    TestRepo.query!(
      "DROP TRIGGER IF EXISTS elzoo_record_job_completion_trg ON #{ctx.prefix}.oban_jobs",
      [],
      log: false
    )

    TestRepo.query!(
      "DROP TABLE IF EXISTS #{ctx.prefix}.elzoo_job_completions",
      [],
      log: false
    )

    # Inside an active Ecto transaction, Jobs.state/3 for a missing job must NOT abort the transaction.
    {:ok, {:absent_ok, 1}} =
      TestRepo.transaction(fn ->
        assert {:ok, :absent} = Jobs.state(o, "q", "missing-in-tx")
        %{rows: [[one]]} = TestRepo.query!("SELECT 1", [], log: false)
        {:absent_ok, one}
      end)

    {:ok, pre_done_id} = Jobs.enqueue(o, Jobs.changeset("q", "pre-done", 3))
    {:ok, pre_live_id} = Jobs.enqueue(o, Jobs.changeset("q", "pre-live", 3))

    TestRepo.query!(
      "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed', completed_at = (now() AT TIME ZONE 'UTC') - interval '5 minutes' WHERE id = $1",
      [pre_done_id],
      log: false
    )

    defmodule ReinstallCompletionsMigration do
      use Ecto.Migration

      def up do
        execute("SET LOCAL TIME ZONE 'Asia/Tokyo'")
        Elzoo.Jobs.Migration.install_completions(prefix())
      end
    end

    :ok =
      Ecto.Migrator.up(TestRepo, 99, ReinstallCompletionsMigration, prefix: ctx.prefix, log: false)

    # R10-11: trigger function pins SECURITY INVOKER and search_path = pg_catalog, pg_temp.
    %{rows: [[prosecdef, proconfig]]} =
      TestRepo.query!(
        "SELECT p.prosecdef, p.proconfig FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = $1 AND p.proname = 'elzoo_record_job_completion'",
        [ctx.prefix],
        log: false
      )

    assert prosecdef == false
    assert proconfig == ["search_path=pg_catalog, pg_temp"]

    # Verify the backfilled instant stayed in UTC (not shifted +9h earlier by Asia/Tokyo)
    # and therefore survives a 1-hour retention prune pass.
    %{rows: [[age_seconds]]} =
      TestRepo.query!(
        "SELECT EXTRACT(EPOCH FROM (now() - recorded_at))::float FROM #{ctx.prefix}.elzoo_job_completions WHERE job_id = $1",
        [pre_done_id],
        log: false
      )

    assert age_seconds >= 290.0 and age_seconds < 600.0
    assert Jobs.prune_completions(o, 3_600) == {:ok, 0}

    TestRepo.query!(
      "DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = ANY($1)",
      [[pre_done_id, pre_live_id]],
      log: false
    )

    assert Jobs.state_by_id(o, pre_done_id) == {:ok, {pre_done_id, "completed"}}
    assert Jobs.state(o, "q", "pre-done") == {:ok, {pre_done_id, "completed"}}
    assert Jobs.state_by_id(o, pre_live_id) == {:ok, :absent}
  end

  test "relay dead-letters poison pills, backs off on non-progress passes, and emits bounded telemetry" do
    mem = start_supervised!({Memory, fold: @fold, limits: @limits})
    store = Memory.store(mem)

    writer =
      start_supervised!({Writer, store: store, stream: "jobs/dl", fold: @fold, limits: @limits})

    {:committed, _} = Writer.append(writer, [{"event", 1, "r1"}], [{"jobs", "poison"}])
    {:committed, _} = Writer.append(writer, [{"event", 1, "r2"}], [{"jobs", "good"}])

    parent = self()
    handler_id = {__MODULE__, :relay_telemetry, make_ref()}

    :telemetry.attach_many(
      handler_id,
      [[:elzoo, :jobs, :relay, :pass], [:elzoo, :jobs, :relay, :dead_letter]],
      fn event, measurements, metadata, _ ->
        send(parent, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    relay =
      start_supervised!(
        {Relay,
         store: store,
         stream: "jobs/dl",
         limit: 10,
         interval_ms: :manual,
         dead_letter: fn item, reason ->
           send(parent, {:dead_lettered, item.payload, reason})
           :ok
         end,
         dead_letter_reasons: [:malformed],
         handle: fn item ->
           if item.payload == "poison", do: {:skip, :malformed}, else: :done
         end}
      )

    assert {:ok, %{acked: [_good], skipped: [], dead_lettered: [{_poison, :malformed}]}} =
             Relay.run_once(relay)

    assert_received {:dead_lettered, "poison", :malformed}

    assert_received {:telemetry, [:elzoo, :jobs, :relay, :dead_letter], %{count: 1},
                     %{reason: :malformed}}

    assert_received {:telemetry, [:elzoo, :jobs, :relay, :pass],
                     %{acked: 1, skipped: 0, dead_lettered: 1}, %{outcome: :ok}}

    assert {:ok, []} = Elzoo.Outbox.pending(store, "jobs/dl", 10)

    # Exponential backoff increments failures on error/non-progress passes and resets on progress.
    Memory.fault(store, :pending, :unavailable)
    assert {:error, :unavailable} = Relay.run_once(relay)
    assert :sys.get_state(relay).failures == 1
    assert {:ok, %{acked: [], skipped: [], dead_lettered: []}} = Relay.run_once(relay)
    assert :sys.get_state(relay).failures == 0
  end
end

defmodule Elzoo.Jobs.FailureMessageTest do
  use ExUnit.Case, async: true
  alias Elzoo.Jobs.TestHelper

  test "failure_message_rules" do
    synthetic_url = "postgres://synthetic_user:synthetic_pass@127.0.0.1:5432/synthetic_db"

    conn_msg =
      TestHelper.failure_message(
        DBConnection.ConnectionError.exception("tcp connect (#{synthetic_url}): econnrefused")
      )

    assert conn_msg ==
             "ELZOO_TEST_DATABASE_URL is unreachable: PostgreSQL tests fail closed (never skipped)"

    refute conn_msg =~ synthetic_url

    type_err =
      Postgrex.QueryError.exception(
        "type `int4` can not be handled by the types module Postgrex.DefaultTypes"
      )

    type_msg = TestHelper.failure_message(type_err)

    assert type_msg ==
             "PostgreSQL test database refused the first query: Postgrex.QueryError: " <>
               "type `int4` can not be handled by the types module Postgrex.DefaultTypes; " <>
               "quote_all_identifiers may be on for this role or database"

    refute type_msg =~ "unreachable"
    refute type_msg =~ synthetic_url

    other_query_msg =
      TestHelper.failure_message(Postgrex.QueryError.exception("other query error"))

    assert other_query_msg ==
             "PostgreSQL test database refused the first query: Postgrex.QueryError: other query error"

    refute other_query_msg =~ "quote_all_identifiers"
    refute other_query_msg =~ "unreachable"

    arg_msg = TestHelper.failure_message(ArgumentError.exception("bad argument"))

    assert arg_msg ==
             "PostgreSQL test database refused the first query: ArgumentError: bad argument"

    refute arg_msg =~ "unreachable"
    refute arg_msg =~ "quote_all_identifiers"
    refute arg_msg =~ synthetic_url

    if env_url = System.get_env("ELZOO_TEST_DATABASE_URL") do
      refute env_url != "" and String.contains?(conn_msg, env_url)
      refute env_url != "" and String.contains?(type_msg, env_url)
      refute env_url != "" and String.contains?(arg_msg, env_url)
    end
  end

  defmodule ExitingJobsRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    defoverridable get_dynamic_repo: 0

    def get_dynamic_repo do
      if :persistent_term.get({__MODULE__, :exit}, false),
        do: exit(:pool_down),
        else: super()
    end
  end

  test "R13-9.2: state, state_by_id, states, cancel, and prune_completions catch :exit as {:error, :unavailable}" do
    url = System.fetch_env!("ELZOO_TEST_DATABASE_URL")
    prefix = "elzoo_r13_jobs_#{System.unique_integer([:positive])}"

    start_supervised!({ExitingJobsRepo, url: url, pool_size: 2, log: false},
      id: ExitingJobsRepo
    )

    on_exit(fn ->
      :persistent_term.erase({ExitingJobsRepo, :exit})

      if Process.whereis(ExitingJobsRepo) do
        ExitingJobsRepo.query!(~s|DROP SCHEMA IF EXISTS "#{prefix}" CASCADE|, [], log: false)
      end
    end)

    ExitingJobsRepo.query!(~s|CREATE SCHEMA "#{prefix}"|, [], log: false)

    defmodule R13JobsObanMig do
      use Ecto.Migration
      def up, do: Oban.Migration.up(version: 14, prefix: prefix())
      def down, do: Oban.Migration.down(version: 1, prefix: prefix())
    end

    :ok =
      Ecto.Migrator.up(ExitingJobsRepo, System.unique_integer([:positive]), R13JobsObanMig,
        prefix: prefix,
        log: false
      )

    oban_name = :"Elzoo.Jobs.ExitingOban#{System.unique_integer([:positive])}"

    start_supervised!(
      {Oban,
       name: oban_name, repo: ExitingJobsRepo, prefix: prefix, testing: :manual, queues: false},
      id: oban_name
    )

    :persistent_term.put({ExitingJobsRepo, :exit}, true)

    assert {:error, :unavailable} = Elzoo.Jobs.state(oban_name, "q", "k")
    assert {:error, :unavailable} = Elzoo.Jobs.state_by_id(oban_name, 1)
    assert {:error, :unavailable} = Elzoo.Jobs.states(oban_name, "q", "k")
    assert {:error, :unavailable} = Elzoo.Jobs.cancel(oban_name, "q", "k")
    assert {:error, :unavailable} = Elzoo.Jobs.prune_completions(oban_name, 60)
  end

  test "R12-15.2: Jobs.Relay.init/1 rejects improper dead_letter_reasons and oversized timer ms" do
    base = [
      store: {Elzoo.DurableLog.Memory, %{}},
      stream: "s",
      handle: fn _ -> :ok end,
      dead_letter: fn _, _ -> :ok end
    ]

    assert {:stop, :invalid_options} =
             Elzoo.Jobs.Relay.init(Keyword.put(base, :dead_letter_reasons, [:a | :b]))

    assert {:stop, :invalid_options} =
             Elzoo.Jobs.Relay.init(Keyword.put(base, :interval_ms, 5_000_000_000))

    assert {:stop, :invalid_options} =
             Elzoo.Jobs.Relay.init(
               base
               |> Keyword.put(:interval_ms, 100)
               |> Keyword.put(:max_backoff_ms, 5_000_000_000)
             )

    # A valid polling interval whose uncapped 16x default exceeds the timer bound clamps its default.
    assert {:ok, state} =
             Elzoo.Jobs.Relay.init(Keyword.put(base, :interval_ms, 345_600_000))

    assert state.max_backoff == 4_294_967_295
  end
end

defmodule Elzoo.Jobs.Issue1765Test do
  use ExUnit.Case, async: false
  alias Elzoo.Jobs
  alias Elzoo.Jobs.{TestHelper, TestRepo, Worker}

  setup_all do
    prefix = TestHelper.setup_database!()
    on_exit(fn -> TestHelper.drop!(prefix) end)
    %{prefix: prefix}
  end

  setup %{prefix: prefix} do
    TestRepo.query!(
      "truncate #{prefix}.oban_jobs, #{prefix}.elzoo_job_completions restart identity",
      [],
      log: false
    )

    :ok
  end

  defp oban(ctx, name),
    do: start_supervised!({Oban, TestHelper.oban_opts(name, ctx.prefix, [])}, id: name) && name

  test "changeset/4 protects reserved args keys and rejects structs/non-maps", ctx do
    cs =
      Jobs.changeset("q", "k", 3, %{
        "v" => 99,
        "queue" => "hijack",
        "job_key" => "hijack",
        "base_backoff_ms" => 500,
        v: 99,
        queue: "hijack_atom",
        job_key: "hijack_atom"
      })

    assert cs.valid?

    assert cs.changes.args == %{
             "v" => 1,
             "queue" => "q",
             "job_key" => "k",
             "base_backoff_ms" => 500
           }

    o = oban(ctx, JobsReservedCheck)
    assert {:ok, id} = Jobs.enqueue(o, cs)
    assert {:ok, {^id, "available"}} = Jobs.state(o, "q", "k")

    for bad <- [URI.parse("https://example.com"), nil, [], 42] do
      assert_raise FunctionClauseError, fn -> Jobs.changeset("q", "k", 3, bad) end
    end
  end

  test "state/3 orders matching rows by desc: j.id with limit(1)", ctx do
    o = oban(ctx, JobsStateOrder)
    args = %{"v" => 1, "queue" => "q-ord", "job_key" => "k-ord"}

    {:ok, %Oban.Job{id: id1}} = Oban.insert(o, Worker.new(args, queue: "q-ord"))
    {:ok, %Oban.Job{id: id2}} = Oban.insert(o, Worker.new(args, queue: "q-ord"))
    assert id2 > id1

    TestRepo.query!(
      "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
      [id2],
      log: false
    )

    assert Jobs.state(o, "q-ord", "k-ord") == {:ok, {id2, "completed"}}
  end

  test "prune_completions/2 uses PostgreSQL now() and rejects out-of-range seconds", ctx do
    o = oban(ctx, JobsPruneBounds)

    for bad <- [0, -1, 2_147_483_648, 9_999_999_999_999, "60", nil] do
      assert Jobs.prune_completions(o, bad) == {:error, :invalid_argument}
    end

    TestRepo.query!(
      """
      INSERT INTO #{ctx.prefix}.elzoo_job_completions (job_id, queue, job_key, state, recorded_at)
      VALUES
        (101, 'q', 'old', 'completed', pg_catalog.now() - interval '120 seconds'),
        (102, 'q', 'fresh', 'completed', pg_catalog.now() - interval '30 seconds')
      """,
      [],
      log: false
    )

    assert Jobs.prune_completions(o, 60) == {:ok, 1}
    assert Jobs.state_by_id(o, 101) == {:ok, :absent}
    assert Jobs.state_by_id(o, 102) == {:ok, {102, "completed"}}
    assert Jobs.prune_completions(o, 2_147_483_647) == {:ok, 0}
  end

  test "nested enqueue/2 uses SAVEPOINT and handles {0, _} delete_all without aborting caller transaction",
       ctx do
    o = oban(ctx, JobsNestedSavepoint)
    {:ok, first} = Jobs.enqueue(o, Jobs.changeset("q", "race-del", 3))

    # 1. Trigger a completion + delete of the new row during insert_and_settle so delete_all sees {0, nil}.
    parent = self()
    handler_id = {__MODULE__, :race_delete, make_ref()}

    :telemetry.attach(
      handler_id,
      [:oban, :engine, :insert_job, :stop],
      fn _, _, %{changeset: cs, job: %Oban.Job{id: new_id}}, _ ->
        if Ecto.Changeset.get_field(cs, :args)["job_key"] == "race-del" do
          Task.async(fn ->
            TestRepo.query!(
              "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
              [first],
              log: false
            )

            TestRepo.query!("DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = $1", [first],
              log: false
            )
          end)
          |> Task.await(30_000)

          # Delete the just-inserted row inside the same transaction so settle_insert's delete_all returns {0, nil}.
          TestRepo.query!("DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = $1", [new_id], log: false)
          send(parent, :raced_and_deleted)
        end
      end,
      nil
    )

    try do
      assert {:ok, {{:ok, other}, {:ok, ^first}, [[1]]}} =
               TestRepo.transaction(fn ->
                 other = Jobs.enqueue(o, Jobs.changeset("q", "beside-race-del", 3))
                 res = Jobs.enqueue(o, Jobs.changeset("q", "race-del", 3))
                 {other, res, TestRepo.query!("SELECT 1", [], log: false).rows}
               end)

      assert_received :raced_and_deleted
      assert Jobs.state_by_id(o, other) == {:ok, {other, "available"}}
    after
      :telemetry.detach(handler_id)
    end

    # 2. A SQL error inside nested settle_insert (after Oban.insert committed inside its inner
    # savepoint) rolls back SAVEPOINT elzoo_jobs_insert so no duplicate row leaks, DBConnection
    # stays connected, PostgreSQL exits 25P02, and the caller's outer transaction commits cleanly.
    {:ok, first_del_fail} = Jobs.enqueue(o, Jobs.changeset("q", "delete-fail", 3))

    TestRepo.query!(
      """
      CREATE FUNCTION #{ctx.prefix}.fail_delete_marked_job()
      RETURNS pg_catalog.trigger
      LANGUAGE plpgsql
      AS $$
      BEGIN
        IF OLD.args->>'job_key' = 'delete-fail' AND OLD.state = 'available' THEN
          RAISE EXCEPTION 'simulated settle delete failure';
        END IF;
        RETURN OLD;
      END;
      $$
      """,
      [],
      log: false
    )

    TestRepo.query!(
      """
      CREATE TRIGGER fail_delete_marked_job_trg
      BEFORE DELETE ON #{ctx.prefix}.oban_jobs
      FOR EACH ROW
      EXECUTE FUNCTION #{ctx.prefix}.fail_delete_marked_job()
      """,
      [],
      log: false
    )

    on_exit(fn ->
      TestRepo.query!(
        "DROP TRIGGER IF EXISTS fail_delete_marked_job_trg ON #{ctx.prefix}.oban_jobs",
        [],
        log: false
      )

      TestRepo.query!(
        "DROP FUNCTION IF EXISTS #{ctx.prefix}.fail_delete_marked_job()",
        [],
        log: false
      )
    end)

    del_fail_handler = {__MODULE__, :race_delete_fail, make_ref()}

    :telemetry.attach(
      del_fail_handler,
      [:oban, :engine, :insert_job, :start],
      fn _, _, %{changeset: cs}, _ ->
        if Ecto.Changeset.get_field(cs, :args)["job_key"] == "delete-fail" do
          Task.async(fn ->
            TestRepo.query!(
              "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
              [first_del_fail],
              log: false
            )

            TestRepo.query!("DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = $1", [first_del_fail],
              log: false
            )
          end)
          |> Task.await(30_000)
        end
      end,
      nil
    )

    try do
      assert {:ok, {{:error, {:exception, Postgrex.Error}}, [[1]], {:ok, survived_id}}} =
               TestRepo.transaction(fn ->
                 failed = Jobs.enqueue(o, Jobs.changeset("q", "delete-fail", 3))
                 probe = TestRepo.query!("SELECT 1", [], log: false).rows
                 survived = Jobs.enqueue(o, Jobs.changeset("q", "after-fail", 3))
                 {failed, probe, survived}
               end)

      assert Jobs.state_by_id(o, survived_id) == {:ok, {survived_id, "available"}}
      assert Jobs.states(o, "q", "delete-fail") == {:ok, [{first_del_fail, "completed"}]}
    after
      :telemetry.detach(del_fail_handler)
    end

    # 3. A BEFORE DELETE trigger returning NULL suppresses delete_all ({0, nil}) while the
    # inserted row still exists: settle_insert verifies existence and rolls back the savepoint
    # (nested) or enqueue transaction (non-nested) so no duplicate runnable job commits.
    {:ok, first_suppressed} = Jobs.enqueue(o, Jobs.changeset("q", "delete-null", 3))
    {:ok, first_suppressed_nested} = Jobs.enqueue(o, Jobs.changeset("q", "delete-null-nested", 3))

    TestRepo.query!(
      """
      CREATE FUNCTION #{ctx.prefix}.suppress_delete_marked_job()
      RETURNS pg_catalog.trigger
      LANGUAGE plpgsql
      AS $$
      BEGIN
        IF OLD.args->>'job_key' IN ('delete-null', 'delete-null-nested') AND OLD.state = 'available' THEN
          RETURN NULL;
        END IF;
        RETURN OLD;
      END;
      $$
      """,
      [],
      log: false
    )

    TestRepo.query!(
      """
      CREATE TRIGGER suppress_delete_marked_job_trg
      BEFORE DELETE ON #{ctx.prefix}.oban_jobs
      FOR EACH ROW
      EXECUTE FUNCTION #{ctx.prefix}.suppress_delete_marked_job()
      """,
      [],
      log: false
    )

    on_exit(fn ->
      TestRepo.query!(
        "DROP TRIGGER IF EXISTS suppress_delete_marked_job_trg ON #{ctx.prefix}.oban_jobs",
        [],
        log: false
      )

      TestRepo.query!(
        "DROP FUNCTION IF EXISTS #{ctx.prefix}.suppress_delete_marked_job()",
        [],
        log: false
      )
    end)

    suppressed_handler = {__MODULE__, :race_delete_null, make_ref()}

    :telemetry.attach(
      suppressed_handler,
      [:oban, :engine, :insert_job, :start],
      fn _, _, %{changeset: cs}, _ ->
        target_id =
          case Ecto.Changeset.get_field(cs, :args)["job_key"] do
            "delete-null" -> first_suppressed
            "delete-null-nested" -> first_suppressed_nested
            _ -> nil
          end

        if target_id do
          Task.async(fn ->
            TestRepo.query!(
              "UPDATE #{ctx.prefix}.oban_jobs SET state = 'completed' WHERE id = $1",
              [target_id],
              log: false
            )

            TestRepo.query!(
              "DELETE FROM #{ctx.prefix}.oban_jobs WHERE id = $1",
              [target_id],
              log: false
            )
          end)
          |> Task.await(30_000)
        end
      end,
      nil
    )

    try do
      # 3a. Non-nested: rolls back the enqueue transaction, returning {:error, :unavailable} with no duplicate job.
      assert {:error, :unavailable} = Jobs.enqueue(o, Jobs.changeset("q", "delete-null", 3))
      assert Jobs.states(o, "q", "delete-null") == {:ok, [{first_suppressed, "completed"}]}

      # 3b. Nested: rolls back SAVEPOINT elzoo_jobs_insert without aborting caller's outer transaction.
      assert {:ok, {{:error, :unavailable}, [[1]], {:ok, ok_after_null}}} =
               TestRepo.transaction(fn ->
                 suppressed = Jobs.enqueue(o, Jobs.changeset("q", "delete-null-nested", 3))
                 probe = TestRepo.query!("SELECT 1", [], log: false).rows
                 ok = Jobs.enqueue(o, Jobs.changeset("q", "after-null", 3))
                 {suppressed, probe, ok}
               end)

      assert Jobs.state_by_id(o, ok_after_null) == {:ok, {ok_after_null, "available"}}

      assert Jobs.states(o, "q", "delete-null-nested") ==
               {:ok, [{first_suppressed_nested, "completed"}]}
    after
      :telemetry.detach(suppressed_handler)
    end
  end
end
