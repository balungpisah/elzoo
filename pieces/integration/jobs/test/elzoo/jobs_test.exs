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
    TestRepo.query!("truncate #{prefix}.oban_jobs restart identity", [], log: false)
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
          TestRepo.query!("TRUNCATE #{prefix}.oban_jobs RESTART IDENTITY", [], log: false)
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
      job_expect(:unique_lock_retry, {:retry, :unique_lock_held}, reply)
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
end
