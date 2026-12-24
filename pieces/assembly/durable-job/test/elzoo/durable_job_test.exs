# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/durable_job_test_helper.exs", __DIR__)

defmodule Elzoo.DurableJobTest do
  use ExUnit.Case, async: false
  import Elzoo.DurableJob.TestHelper
  alias Elzoo.DurableJob
  alias Elzoo.DurableJob.{Run, Submitter, TestRepo}
  alias Elzoo.DurableLog.{Memory, Writer}
  alias Elzoo.{Jobs, Outbox}

  setup_all do
    prefix = setup_database!()
    on_exit(fn -> drop!(prefix) end)
    %{prefix: prefix}
  end

  defp run_stream(f, key), do: Run.run_stream(f.queue, key)

  defp submit(f, key, input \\ [1, 2, 3], policy \\ fast(), deadline \\ far()),
    do: DurableJob.submit(f.queue, key, input, policy, deadline)

  defp counting_handler(fail_calls, failure) do
    counter = :counters.new(1, [])

    fn input ->
      :counters.add(counter, 1, 1)

      if :counters.get(counter, 1) <= fail_calls,
        do: {:error, failure},
        else: {:ok, Enum.sum(input)}
    end
  end

  defp job_row(f, id) do
    %{rows: [[state, attempt]]} =
      TestRepo.query!("select state, attempt from #{f.prefix}.oban_jobs where id = $1", [id],
        log: false
      )

    {state, attempt}
  end

  defp job_id(f, key) do
    {:ok, {id, _}} = Jobs.state(f.oban, f.queue, key)
    id
  end

  defp raw_append(store, stream, records, versions \\ [1]) do
    fold = %{Run.store_fold() | initial: 0, versions: versions, reduce: fn n, _, _, _ -> n + 1 end}
    {:ok, w} = Writer.start_link(store: store, stream: stream, fold: fold, limits: Run.limits())
    result = Writer.append(w, records)
    GenServer.stop(w)
    result
  end

  for backend <- [:memory, :postgres] do
    @tag backend: backend
    test "DJ1 #{backend}: submit, relay, attempt 1 succeeds", %{prefix: prefix} do
      f = flow(prefix, unquote(backend))
      assert submit(f, "k1") == {:ok, %{phase: :submitted}}
      assert DurableJob.status(f.queue, "k1") |> elem(1) |> Map.get(:phase) == :submitted
      # #1125: a key no request can hold is not found, as before the lookup.
      assert DurableJob.status(f.queue, "") == {:error, :not_found}
      assert DurableJob.cancel(f.queue, "", "operator") == {:error, :not_found}
      assert {:ok, %{acked: [_], skipped: []}} = relay!(f.queue)
      poll(fn -> phase(f, "k1") == :succeeded end)
      assert kinds(f.store, run_stream(f, "k1")) == ~w(accepted attempt_started succeeded)
      assert kinds(f.store, Run.submission_stream(f.queue)) == ~w(requested)
      assert {:ok, []} = Outbox.pending(f.store, Run.submission_stream(f.queue), 10)

      assert {:ok, %{result: 6, attempts_made: 1, stalled: false}} =
               DurableJob.status(f.queue, "k1")

      poll(fn -> oban_state(f, "k1") == "completed" end)
    end

    @tag backend: backend
    test "DJ4 #{backend}: transient failures until attempt 3, deterministic records", %{
      prefix: prefix
    } do
      f = flow(prefix, unquote(backend), handler: counting_handler(2, :transient))
      {:ok, _} = submit(f, "k4", [5])
      {:ok, _} = relay!(f.queue)
      poll(fn -> phase(f, "k4") == :succeeded end)

      assert kinds(f.store, run_stream(f, "k4")) ==
               ~w(accepted attempt_started attempt_failed attempt_started attempt_failed attempt_started succeeded)

      assert {:ok, %{result: 5, attempts_made: 3}} = DurableJob.status(f.queue, "k4")
    end

    @tag backend: backend
    test "DJ11 #{backend}: rescued-but-alive stale attempt is re-classified stale and snoozes (success)",
         %{prefix: prefix} do
      stale_attempt(prefix, unquote(backend), {:ok, 100})
    end
  end

  test "DJ11 postgres: stale attempt failing after the rescue cannot move the Run", %{
    prefix: prefix
  } do
    stale_attempt(prefix, :postgres, {:error, :transient})
  end

  defp stale_attempt(prefix, backend, stale_result) do
    f = flow(prefix, backend, handler: blocking_handler(self()))
    {:ok, _} = submit(f, "k11", [4, 5])
    {:ok, _} = relay!(f.queue)
    assert_receive {:entered, e1, _}, 10_000
    id = job_id(f, "k11")
    {:ok, [_]} = Oban.Engine.rescue_jobs(Oban.config(f.oban), Oban.Job, rescue_after: 0)
    assert_receive {:entered, e2, _}, 10_000
    assert job_row(f, id) == {"executing", 2}
    send(e1, {:release, stale_result})
    Process.sleep(300)
    assert phase(f, "k11") == :active
    assert job_row(f, id) == {"executing", 2}
    send(e2, {:release, {:ok, 9}})
    poll(fn -> phase(f, "k11") == :succeeded end)
    records = records(f.store, run_stream(f, "k11"))
    assert Enum.map(records, &elem(&1, 0)) == ~w(accepted attempt_started attempt_started succeeded)
    assert {"succeeded", %{"attempt" => 2, "result" => 9}} = List.last(records)
    poll(fn -> job_row(f, id) == {"completed", 2} end)
  end

  test "DJ2 duplicate submits; a competing Submitter is fenced by the stream CAS", %{prefix: prefix} do
    f = flow(prefix, :postgres)
    deadline = far()
    {:ok, _} = submit(f, "k2", [1, 2, 3], fast(), deadline)
    assert {:duplicate, {:ok, %{phase: :submitted}}} = submit(f, "k2", [1, 2, 3], fast(), deadline)
    assert submit(f, "k2", [9], fast(), deadline) == {:error, :job_key_conflict}
    assert submit(f, "k2", [1, 2, 3], fast(), deadline + 1) == {:error, :job_key_conflict}
    {:ok, other} = Submitter.start_link(name: :elzoo_dj2_other, store: f.store, queue: f.queue)
    {:ok, request} = Run.request("k2b", [7], fast(), deadline, System.os_time(:millisecond))
    assert {:ok, _} = Submitter.submit(other, request)
    assert {:duplicate, _} = submit(f, "k2b", [7], fast(), deadline)
    GenServer.stop(other)
    assert kinds(f.store, Run.submission_stream(f.queue)) == ~w(requested requested)
    {:ok, %{acked: acked}} = relay!(f.queue)
    assert length(acked) == 2
    poll(fn -> phase(f, "k2") == :succeeded and phase(f, "k2b") == :succeeded end)
    assert kinds(f.store, run_stream(f, "k2")) == ~w(accepted attempt_started succeeded)
  end

  test "DJ3 relay crash between insert and ack, held unique lock, foreign accepted", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres)
    cfg = :persistent_term.get({DurableJob, f.queue})
    {:ok, _} = submit(f, "k3a")
    {:ok, [item]} = Outbox.pending(f.store, Run.submission_stream(f.queue), 10)
    assert DurableJob.relay(cfg, item) == :done
    assert {:ok, %{acked: [_]}} = relay!(f.queue)
    poll(fn -> phase(f, "k3a") == :succeeded end)
    assert kinds(f.store, run_stream(f, "k3a")) == ~w(accepted attempt_started succeeded)

    parent = self()

    holder =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          {:ok, _} = Jobs.enqueue(f.oban, Jobs.changeset(f.queue, "k3b", 5))
          send(parent, :held)
          receive do: (:rollback -> TestRepo.rollback(:test))
        end)
      end)

    assert_receive :held, 5_000
    {:ok, _} = submit(f, "k3b")
    assert {:ok, %{acked: [], skipped: [{_, :unique_lock_held}]}} = relay!(f.queue)
    send(holder.pid, :rollback)
    Task.await(holder)
    assert {:ok, %{acked: [_]}} = relay!(f.queue)
    poll(fn -> phase(f, "k3b") == :succeeded end)

    {:ok, request} = Run.request("k3c", [1], fast(), far(), System.os_time(:millisecond))

    {:committed, 1} =
      raw_append(f.store, run_stream(f, "k3c"), [
        {"accepted", 1, Run.encode(%{"request" => request, "submission" => "jobs/other/1/1"})}
      ])

    {:ok, _} = submit(f, "k3c", [1])
    assert {:ok, %{acked: [], skipped: [{_, :foreign_run}]}} = relay!(f.queue)
    assert {:ok, [_]} = Outbox.pending(f.store, Run.submission_stream(f.queue), 10)
  end

  test "DJ3a crash after submit commit, before the relay ever ran", %{prefix: prefix} do
    f = flow(prefix, :postgres)
    {:ok, _} = submit(f, "k3x")
    stop_supervised!({DurableJob, f.queue})
    start_job(f.queue, f.store, f.oban, [])
    assert {:ok, %{acked: [_]}} = relay!(f.queue)
    poll(fn -> phase(f, "k3x") == :succeeded end)
    assert kinds(f.store, run_stream(f, "k3x")) == ~w(accepted attempt_started succeeded)
  end

  test "DJ5 retry exhaustion records exhausted at the budget", %{prefix: prefix} do
    f = flow(prefix, :postgres, handler: fn _ -> {:error, :transient} end)
    {:ok, _} = submit(f, "k5", [1], max_attempts: 2, base_backoff_ms: 0, max_backoff_ms: 0)
    {:ok, _} = relay!(f.queue)
    poll(fn -> phase(f, "k5") == :exhausted end)

    assert kinds(f.store, run_stream(f, "k5")) ==
             ~w(accepted attempt_started attempt_failed attempt_started exhausted)

    poll(fn -> oban_state(f, "k5") == "cancelled" end)
    assert {:ok, %{attempts_made: 2}} = DurableJob.status(f.queue, "k5")
  end

  test "DJ6 permanent failure is not retried", %{prefix: prefix} do
    f = flow(prefix, :postgres, handler: fn _ -> {:error, :permanent} end)
    {:ok, _} = submit(f, "k6")
    {:ok, _} = relay!(f.queue)
    poll(fn -> phase(f, "k6") == :failed end)
    assert kinds(f.store, run_stream(f, "k6")) == ~w(accepted attempt_started failed)
    poll(fn -> oban_state(f, "k6") == "cancelled" end)
  end

  test "DJ7 deadline passes while waiting; a completion after the deadline expires", %{
    prefix: prefix
  } do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    now = fn -> Agent.get(clock, & &1) end
    f = flow(prefix, :postgres, now_ms: now, handler: fn _ -> {:error, :transient} end)
    policy = [max_attempts: 3, base_backoff_ms: 1_000, max_backoff_ms: 1_000]
    {:ok, _} = DurableJob.submit(f.queue, "k7a", [1], policy, 2_000_000)
    {:ok, _} = relay!(f.queue)
    poll(fn -> phase(f, "k7a") == :waiting end)
    Agent.update(clock, fn _ -> 2_000_001 end)
    poll(fn -> phase(f, "k7a") == :expired end)

    assert kinds(f.store, run_stream(f, "k7a")) ==
             ~w(accepted attempt_started attempt_failed expired)

    Agent.update(clock, fn _ -> 1_000_000 end)

    late = fn input ->
      Agent.update(clock, fn _ -> 2_000_001 end)
      {:ok, Enum.sum(input)}
    end

    g = flow(prefix, :postgres, now_ms: now, handler: late)
    {:ok, _} = DurableJob.submit(g.queue, "k7b", [1], fast(), 2_000_000)
    {:ok, _} = relay!(g.queue)
    poll(fn -> phase(g, "k7b") == :expired end)
    assert kinds(g.store, run_stream(g, "k7b")) == ~w(accepted attempt_started expired)
  end

  # ELZ-205: `submit/5` compares `deadline_ms` with the clock only for a job key
  # that is not stored; a stored key is answered from the stored request.
  defp late_flow(prefix, backend) do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    f = flow(prefix, backend, now_ms: fn -> Agent.get(clock, & &1) end)
    Map.put(f, :clock, clock)
  end

  defp pass_deadline(f), do: Agent.update(f.clock, fn _ -> 2_000_001 end)

  for backend <- [:memory, :postgres] do
    @tag backend: backend
    test "late_identical_retry_is_duplicate #{backend}: the stored answer after the deadline", %{
      prefix: prefix
    } do
      f = late_flow(prefix, unquote(backend))

      assert DurableJob.submit(f.queue, "k205a", [1, 2], fast(), 2_000_000) ==
               {:ok, %{phase: :submitted}}

      pass_deadline(f)
      stored = DurableJob.status(f.queue, "k205a")
      assert {:ok, %{phase: :submitted}} = stored

      assert DurableJob.submit(f.queue, "k205a", [1, 2], fast(), 2_000_000) ==
               {:duplicate, stored}

      assert kinds(f.store, Run.submission_stream(f.queue)) == ~w(requested)
    end

    @tag backend: backend
    test "late_conflict_is_conflict #{backend}: another input or deadline after the deadline",
         %{prefix: prefix} do
      f = late_flow(prefix, unquote(backend))
      {:ok, _} = DurableJob.submit(f.queue, "k205b", [1, 2], fast(), 2_000_000)
      pass_deadline(f)
      before = records(f.store, Run.submission_stream(f.queue))
      assert [{"requested", _}] = before

      assert DurableJob.submit(f.queue, "k205b", [9], fast(), 2_000_000) ==
               {:error, :job_key_conflict}

      assert DurableJob.submit(f.queue, "k205b", [1, 2], fast(), 2_000_001) ==
               {:error, :job_key_conflict}

      assert DurableJob.submit(f.queue, "k205b", [1, 2], fast(), 3_000_000) ==
               {:error, :job_key_conflict}

      assert records(f.store, Run.submission_stream(f.queue)) == before
    end

    @tag backend: backend
    test "late_new_key_is_refused #{backend}: nothing is stored, no Oban job", %{prefix: prefix} do
      f = late_flow(prefix, unquote(backend))
      pass_deadline(f)

      assert DurableJob.submit(f.queue, "k205c", [1], fast(), 2_000_000) ==
               {:error, {:invalid, :deadline_ms}}

      assert DurableJob.submit(f.queue, "k205c", [1], fast(), 2_000_001) ==
               {:error, {:invalid, :deadline_ms}}

      assert kinds(f.store, Run.submission_stream(f.queue)) == []
      assert {:ok, %{acked: [], skipped: []}} = relay!(f.queue)
      assert oban_state(f, "k205c") == :absent
      assert DurableJob.status(f.queue, "k205c") == {:error, :not_found}

      # a deadline after the clock is stored again under the same key
      assert DurableJob.submit(f.queue, "k205c", [1], fast(), 2_000_002) ==
               {:ok, %{phase: :submitted}}
    end
  end

  test "late_new_key_is_refused: a deadline that is not an integer never reaches the Submitter",
       %{prefix: prefix} do
    f = late_flow(prefix, :memory)
    pid = DurableJob.process(f.queue, :submitter)
    assert is_pid(pid)
    :ok = :sys.suspend(pid)

    try do
      for bad <- ["soon", 1.5, nil, :infinity] do
        call = Task.async(fn -> DurableJob.submit(f.queue, "k205d", [1], fast(), bad) end)
        result = Task.yield(call, 2_000) || Task.shutdown(call, :brutal_kill)
        assert result == {:ok, {:error, {:invalid, :deadline_ms}}}

        # the Submitter is suspended: a message sent to it would stay in its mailbox
        assert Process.info(pid, :message_queue_len) == {:message_queue_len, 0}
      end

      # control: a new key with a deadline that is not later than the clock
      # reaches the Submitter, which is suspended, so the call does not return
      late = Task.async(fn -> DurableJob.submit(f.queue, "k205d", [1], fast(), 1_000_000) end)
      assert Task.yield(late, 300) == nil
      poll(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end)

      :ok = :sys.resume(pid)
      assert Task.await(late) == {:error, {:invalid, :deadline_ms}}
    after
      # resume is idempotent for a running process; a failed assertion above
      # must not leave the Submitter suspended
      :sys.resume(pid)
    end

    assert kinds(f.store, Run.submission_stream(f.queue)) == []
  end

  test "late_submit_reaches_submitter: a late new key against an unreachable store is :unavailable",
       %{prefix: prefix} do
    {:ok, repo} =
      Elzoo.DurableJob.UnreachableRepo.start_link(
        url: "ecto://nobody:nobody@localhost:1/none",
        pool_size: 1,
        queue_target: 50,
        queue_interval: 100,
        backoff_type: :stop,
        log: false
      )

    Process.unlink(repo)

    on_exit(fn ->
      try do
        Supervisor.stop(repo)
      catch
        :exit, _ -> :ok
      end
    end)

    store =
      Elzoo.DurableLog.Postgres.store(Elzoo.DurableJob.UnreachableRepo,
        fold: Run.store_fold(),
        limits: Run.limits()
      )

    {:ok, clock} = Agent.start_link(fn -> 2_000_001 end)
    f = flow(prefix, :postgres, store: store, now_ms: fn -> Agent.get(clock, & &1) end)

    assert DurableJob.submit(f.queue, "k205e", [1], fast(), 2_000_000) ==
             {:error, :unavailable}
  end

  test "DJ8 cancel while waiting, while active, after success", %{prefix: prefix} do
    f = flow(prefix, :postgres, handler: fn _ -> {:error, :transient} end)

    {:ok, _} =
      submit(f, "k8a", [1], max_attempts: 3, base_backoff_ms: 60_000, max_backoff_ms: 60_000)

    {:ok, _} = relay!(f.queue)
    poll(fn -> phase(f, "k8a") == :waiting end)
    assert DurableJob.cancel(f.queue, "k8a", "operator") == {:ok, :cancelled}
    poll(fn -> oban_state(f, "k8a") == "cancelled" end)
    assert List.last(kinds(f.store, run_stream(f, "k8a"))) == "cancelled"

    g = flow(prefix, :postgres, handler: blocking_handler(self()))
    {:ok, _} = submit(g, "k8b")
    {:ok, _} = relay!(g.queue)
    assert_receive {:entered, pid, _}, 10_000
    assert DurableJob.cancel(g.queue, "k8b", "operator") == {:ok, :cancelled}
    send(pid, {:release, {:ok, 1}})
    poll(fn -> oban_state(g, "k8b") == "cancelled" end)
    Process.sleep(200)
    assert kinds(g.store, run_stream(g, "k8b")) == ~w(accepted attempt_started cancelled)

    h = flow(prefix, :postgres)
    {:ok, _} = submit(h, "k8c")
    {:ok, _} = relay!(h.queue)
    poll(fn -> phase(h, "k8c") == :succeeded end)
    assert DurableJob.cancel(h.queue, "k8c", "operator") == {:error, {:terminal, :succeeded}}
    assert DurableJob.cancel(h.queue, "missing", "operator") == {:error, :not_found}
  end

  test "DJ8 (d) cancel before relay, and after accepted while the insert is blocked", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres)
    {:ok, _} = submit(f, "k8d")
    assert DurableJob.cancel(f.queue, "k8d", "operator") == {:ok, :cancelled}
    assert kinds(f.store, run_stream(f, "k8d")) == ~w(cancelled)
    assert {:ok, %{acked: [_], skipped: []}} = relay!(f.queue)
    assert oban_state(f, "k8d") == :absent
    assert phase(f, "k8d") == :cancelled

    parent = self()

    holder =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          {:ok, _} = Jobs.enqueue(f.oban, Jobs.changeset(f.queue, "k8e", 5))
          send(parent, :held)
          receive do: (:rollback -> TestRepo.rollback(:test))
        end)
      end)

    assert_receive :held, 5_000
    {:ok, _} = submit(f, "k8e")
    assert {:ok, %{skipped: [{_, :unique_lock_held}]}} = relay!(f.queue)
    assert DurableJob.cancel(f.queue, "k8e", "operator") == {:ok, :cancelled}
    send(holder.pid, :rollback)
    Task.await(holder)
    assert {:ok, %{acked: [_]}} = relay!(f.queue)
    assert oban_state(f, "k8e") == :absent
    assert kinds(f.store, run_stream(f, "k8e")) == ~w(accepted cancelled)
  end

  test "DJ10 Oban, Repo and Assembly restart while waiting does not reset the budget", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres, handler: fn _ -> {:error, :transient} end)
    {:ok, _} = submit(f, "k10", [1], max_attempts: 2, base_backoff_ms: 2_000, max_backoff_ms: 2_000)
    {:ok, _} = relay!(f.queue)
    poll(fn -> phase(f, "k10") == :waiting end)
    [{"accepted", %{"request" => before}} | _] = records(f.store, run_stream(f, "k10"))
    stop_supervised!({DurableJob, f.queue})
    stop_supervised!(f.oban)
    :ok = Supervisor.stop(TestRepo)
    {:ok, repo} = TestRepo.start_link(url: url!(), pool_size: 20, log: false)
    Process.unlink(repo)
    start_oban(f.oban, prefix, f.queue, [])
    start_job(f.queue, f.store, f.oban, handler: fn _ -> {:error, :transient} end)
    poll(fn -> phase(f, "k10") == :exhausted end)
    records = records(f.store, run_stream(f, "k10"))

    assert Enum.map(records, &elem(&1, 0)) ==
             ~w(accepted attempt_started attempt_failed attempt_started exhausted)

    assert [{"accepted", %{"request" => ^before}} | _] = records
    assert for({"attempt_started", %{"attempt" => n}} <- records, do: n) == [1, 2]
  end

  test "DJ12 a second Oban job for one Run yields; one attempt, one terminal record", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres, handler: blocking_handler(self()))
    {:ok, _} = submit(f, "k12")
    {:ok, _} = relay!(f.queue)
    assert_receive {:entered, pid, _}, 10_000

    {:ok, dup} =
      Oban.insert(
        f.oban,
        Elzoo.Jobs.Worker.new(%{"v" => 1, "queue" => f.queue, "job_key" => "k12"},
          queue: f.queue,
          max_attempts: 5
        )
      )

    poll(fn -> elem(job_row(f, dup.id), 0) == "cancelled" end)
    send(pid, {:release, {:ok, 3}})
    poll(fn -> phase(f, "k12") == :succeeded end)
    assert kinds(f.store, run_stream(f, "k12")) == ~w(accepted attempt_started succeeded)
  end

  test "DJ13 reply lost after the succeeded commit: worker survives, no second succeeded", %{
    prefix: prefix
  } do
    store = store(:memory, prefix)
    handler = fn input -> Memory.fault(store, :append, :reply_loss) && {:ok, Enum.sum(input)} end
    f = flow(prefix, :memory, store: store, handler: handler)
    {:ok, _} = submit(f, "k13")
    {:ok, _} = relay!(f.queue)
    poll(fn -> oban_state(f, "k13") == "cancelled" end)
    assert kinds(store, run_stream(f, "k13")) == ~w(accepted attempt_started succeeded)
    assert phase(f, "k13") == :succeeded
    # The indeterminate append snoozed (no Oban attempt consumed); the next
    # execution re-fetched at the same attempt and cancelled on the terminal Run.
    id = job_id(f, "k13")
    assert job_row(f, id) == {"cancelled", 1}
    assert snoozed(f, id) == 1
  end

  defp snoozed(f, id) do
    %{rows: [[n]]} =
      TestRepo.query!(
        "select coalesce((meta->>'snoozed')::int, 0) from #{f.prefix}.oban_jobs where id = $1",
        [id],
        log: false
      )

    n
  end

  # W5 at the process boundary: run perform/2 inside Jobs.Worker.trapping/1 in a
  # Task, as Oban does. Inside the trapped fun the links and mailbox are read
  # after perform/2 returns; after trapping/1 returns the Task reports and waits
  # so the test can check it is alive and its links are unchanged.
  defp trapped_perform(cfg, job) do
    parent = self()

    task =
      Task.async(fn ->
        outer = Process.info(self(), :links)

        inner =
          Elzoo.Jobs.Worker.trapping(fn ->
            before = Process.info(self(), :links)
            result = DurableJob.perform(cfg, job)
            links = Process.info(self(), :links)

            leaked =
              receive do
                {:EXIT, _, _} = exit -> exit
              after
                0 -> nil
              end

            %{result: result, before: before, links: links, leaked: leaked}
          end)

        send(parent, {:trapping_returned, self()})
        receive do: (:finish -> :ok)
        %{inner: inner, outer: outer, outer_after: Process.info(self(), :links)}
      end)

    assert_receive {:trapping_returned, pid}, 30_000
    assert Process.alive?(pid)
    send(pid, :finish)
    out = Task.await(task, 30_000)
    assert out.inner.links == out.inner.before
    assert out.inner.leaked == nil
    assert out.outer_after == out.outer
    out.inner.result
  end

  defp manual_job(f, key) do
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, key)
    {:ok, _} = relay!(f.queue)
    args = %{"v" => 1, "queue" => f.queue, "job_key" => key}

    {:persistent_term.get({DurableJob, f.queue}),
     %Oban.Job{id: job_id(f, key), attempt: 1, args: args}}
  end

  test "DJ13b reply lost: the stopped Writer leaves no link or EXIT behind the snooze", %{
    prefix: prefix
  } do
    store = store(:memory, prefix)
    handler = fn input -> Memory.fault(store, :append, :reply_loss) && {:ok, Enum.sum(input)} end
    f = flow(prefix, :memory, store: store, handler: handler)
    {cfg, job} = manual_job(f, "k13b")
    assert {:snooze, _} = trapped_perform(cfg, job)
    assert kinds(store, run_stream(f, "k13b")) == ~w(accepted attempt_started succeeded)
  end

  @tag timeout: 120_000
  test "DJ13c killed Writer after a call timeout leaves no link or EXIT behind the snooze", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres, writer_timeout_ms: 1_000)
    {cfg, job} = manual_job(f, "k13c")
    lock = hold_head_lock(prefix, run_stream(f, "k13c"), 3_000)
    assert {:snooze, _} = trapped_perform(cfg, job)
    Task.await(lock, 20_000)
  end

  test "DJ13d success: the stopped Writer leaves no link or EXIT behind", %{prefix: prefix} do
    f = flow(prefix, :memory)
    {cfg, job} = manual_job(f, "k13d")
    assert trapped_perform(cfg, job) == :ok
    assert kinds(f.store, run_stream(f, "k13d")) == ~w(accepted attempt_started succeeded)
  end

  test "DJ13e owner death takes the linked Writer down while the attempt runs", %{prefix: prefix} do
    parent = self()
    f = flow(prefix, :memory, handler: blocking_handler(parent))
    {cfg, job} = manual_job(f, "k13e")

    pid =
      spawn(fn ->
        send(parent, {:links_before, Process.info(self(), :links)})
        Elzoo.Jobs.Worker.trapping(fn -> DurableJob.perform(cfg, job) end)
      end)

    assert_receive {:links_before, {:links, before}}, 5_000
    assert_receive {:entered, ^pid, _}, 10_000
    {:links, now} = Process.info(pid, :links)
    assert [writer] = now -- before
    ref = Process.monitor(writer)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^writer, _}, 5_000
  end

  test "W6 deviation: retry backoff is indexed by the Oban attempt, unchanged by a snooze", %{
    prefix: prefix
  } do
    args = %{"base_backoff_ms" => 1_000, "max_backoff_ms" => 60_000}
    # backoff/1 sees only the Oban attempt: attempt 3 gives 4 s even if the Run is at attempt 1.
    assert DurableJob.backoff(%Oban.Job{attempt: 1, args: args}) == 1
    assert DurableJob.backoff(%Oban.Job{attempt: 3, args: args}) == 4

    store = store(:memory, prefix)
    f = flow(prefix, :memory, store: store, handler: fn _ -> {:error, :transient} end, snooze_s: 1)
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "kb", [1], max_attempts: 3, base_backoff_ms: 5_000, max_backoff_ms: 60_000)
    {:ok, _} = relay!(f.queue)
    id = job_id(f, "kb")
    :ok = Memory.fault(store, :read, :unavailable)
    :ok = Oban.resume_queue(f.oban, queue: f.queue)
    poll(fn -> elem(job_row(f, id), 0) == "retryable" end)

    %{rows: [[attempt, delay]]} =
      TestRepo.query!(
        "select attempt, extract(epoch from scheduled_at - attempted_at)::float from #{f.prefix}.oban_jobs where id = $1",
        [id],
        log: false
      )

    assert snoozed(f, id) == 1
    assert attempt == 1
    assert delay > 4.5 and delay < 6.0
    assert kinds(store, run_stream(f, "kb")) == ~w(accepted attempt_started attempt_failed)
  end

  test "DJ14 damaged Run stream, record version 2 and args version 2 are refused", %{prefix: prefix} do
    f = flow(prefix, :postgres)

    {:committed, 1} =
      raw_append(f.store, run_stream(f, "k14"), [
        {"succeeded", 1, Run.encode(%{"attempt" => 9, "result" => 1})}
      ])

    {:ok, id} = Jobs.enqueue(f.oban, Jobs.changeset(f.queue, "k14", 3))
    poll(fn -> elem(job_row(f, id), 0) == "cancelled" end)
    assert DurableJob.status(f.queue, "k14") == {:error, :damaged}
    assert kinds(f.store, run_stream(f, "k14")) == ~w(succeeded)

    {:ok, pid} =
      Memory.start_link(fold: %{Run.store_fold() | versions: [1, 2]}, limits: Run.limits())

    v2 = Memory.store(pid)
    g = flow(prefix, :memory, store: v2)
    {:ok, request} = Run.request("k14b", [1], fast(), far(), System.os_time(:millisecond))

    {:committed, 1} =
      raw_append(
        v2,
        run_stream(g, "k14b"),
        [
          {"accepted", 2, Run.encode(%{"request" => request, "submission" => "x/1/1"})}
        ],
        [1, 2]
      )

    {:ok, id2} = Jobs.enqueue(g.oban, Jobs.changeset(g.queue, "k14b", 3))
    poll(fn -> elem(job_row(g, id2), 0) == "cancelled" end)
    assert DurableJob.status(g.queue, "k14b") == {:error, :damaged}

    {:ok, j} =
      Oban.insert(
        f.oban,
        Elzoo.Jobs.Worker.new(%{"v" => 2, "queue" => f.queue, "job_key" => "k14c"}, queue: f.queue)
      )

    poll(fn -> elem(job_row(f, j.id), 0) == "cancelled" end)
  end

  test "DJ15 unreachable PostgreSQL store: worker snoozes without consuming Oban or Run attempts",
       %{prefix: prefix} do
    {:ok, repo} =
      Elzoo.DurableJob.UnreachableRepo.start_link(
        url: "ecto://nobody:nobody@localhost:1/none",
        pool_size: 1,
        queue_target: 50,
        queue_interval: 100,
        backoff_type: :stop,
        log: false
      )

    Process.unlink(repo)

    # backoff_type: :stop can end the pool by itself: the Repo may already be gone.
    on_exit(fn ->
      try do
        Supervisor.stop(repo)
      catch
        :exit, _ -> :ok
      end
    end)

    store =
      Elzoo.DurableLog.Postgres.store(Elzoo.DurableJob.UnreachableRepo,
        fold: Run.store_fold(),
        limits: Run.limits()
      )

    f = flow(prefix, :postgres, store: store, snooze_s: 60)
    assert submit(f, "k15") == {:error, :unavailable}
    {:ok, id} = Jobs.enqueue(f.oban, Jobs.changeset(f.queue, "k15", 3))
    poll(fn -> job_row(f, id) == {"scheduled", 0} end)
    assert DurableJob.status(f.queue, "k15") == {:error, :unavailable}
  end

  test "DJ16 provider job cancelled outside the Assembly while waiting: stalled, no deadline record",
       %{prefix: prefix} do
    f = flow(prefix, :postgres, handler: fn _ -> {:error, :transient} end)

    {:ok, _} =
      submit(f, "k16", [1], max_attempts: 3, base_backoff_ms: 60_000, max_backoff_ms: 60_000)

    {:ok, _} = relay!(f.queue)
    poll(fn -> phase(f, "k16") == :waiting end)
    :ok = Oban.cancel_job(f.oban, job_id(f, "k16"))
    poll(fn -> oban_state(f, "k16") == "cancelled" end)
    assert {:ok, %{phase: :waiting, stalled: true}} = DurableJob.status(f.queue, "k16")
    assert kinds(f.store, run_stream(f, "k16")) == ~w(accepted attempt_started attempt_failed)
  end

  test "DJ17 entry points refuse inside a caller transaction on the configured Repo", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres)
    {:ok, _} = submit(f, "k17")

    assert {:ok, results} =
             TestRepo.transaction(fn ->
               {submit(f, "k17b"), DurableJob.cancel(f.queue, "k17", "op"),
                DurableJob.status(f.queue, "k17")}
             end)

    assert results ==
             {{:error, :caller_transaction}, {:error, :caller_transaction},
              {:error, :caller_transaction}}

    assert kinds(f.store, Run.submission_stream(f.queue)) == ~w(requested)
    assert kinds(f.store, run_stream(f, "k17")) == []
  end

  defp oban_errors(f, id) do
    %{rows: [[n]]} =
      TestRepo.query!(
        "select cardinality(errors) from #{f.prefix}.oban_jobs where id = $1",
        [id],
        log: false
      )

    n
  end

  defp catching(fun) do
    fun.()
  catch
    :exit, reason -> {:caught_exit, elem(reason, 0)}
  end

  @tag timeout: 120_000
  test "DJ21 a Store write slower than the GenServer default is not charged and does not crash",
       %{prefix: prefix} do
    # worker: attempt_started blocks on the Run head lock for 7 s (> 5 s default)
    f = flow(prefix, :postgres)
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "s1", [1, 2], max_attempts: 1, base_backoff_ms: 0, max_backoff_ms: 0)
    {:ok, _} = relay!(f.queue)
    id = job_id(f, "s1")
    lock = hold_head_lock(prefix, run_stream(f, "s1"), 7_000)
    :ok = Oban.resume_queue(f.oban, queue: f.queue)
    Task.await(lock, 20_000)
    poll(fn -> Run.terminal?(phase(f, "s1")) end)
    assert phase(f, "s1") == :succeeded
    assert kinds(f.store, run_stream(f, "s1")) == ~w(accepted attempt_started succeeded)
    poll(fn -> elem(job_row(f, id), 0) == "completed" end)
    assert {job_row(f, id), oban_errors(f, id)} == {{"completed", 1}, 0}

    # submit: the submission-stream head is locked for 7 s
    g = flow(prefix, :postgres)
    {:ok, _} = submit(g, "s2a")
    submitter = DurableJob.process(g.queue, :submitter)
    relay = DurableJob.process(g.queue, :relay)
    lock = hold_head_lock(prefix, Run.submission_stream(g.queue), 7_000)
    assert catching(fn -> submit(g, "s2b") end) == {:ok, %{phase: :submitted}}
    Task.await(lock, 20_000)
    assert DurableJob.process(g.queue, :submitter) == submitter
    assert DurableJob.process(g.queue, :relay) == relay

    # cancel: the Run head is locked for 7 s
    h = flow(prefix, :postgres)
    :ok = Oban.pause_queue(h.oban, queue: h.queue)
    {:ok, _} = submit(h, "s3")
    {:ok, _} = relay!(h.queue)
    lock = hold_head_lock(prefix, run_stream(h, "s3"), 7_000)
    assert catching(fn -> DurableJob.cancel(h.queue, "s3", "operator") end) == {:ok, :cancelled}
    Task.await(lock, 20_000)
    assert List.last(kinds(h.store, run_stream(h, "s3"))) == "cancelled"
  end

  @tag timeout: 120_000
  test "DJ21b writer call timeout shorter than the held lock: worker snoozes, submit and cancel are indeterminate",
       %{prefix: prefix} do
    probe = writer_timeout_probe(prefix, "t1", :blocked)
    token = probe.token

    f =
      flow(prefix, :postgres,
        store: probe.store,
        test_hook: probe.hook,
        writer_timeout_ms: 1_000
      )

    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "t1", [3], max_attempts: 1, base_backoff_ms: 0, max_backoff_ms: 0)
    {:ok, _} = relay!(f.queue)
    id = job_id(f, "t1")
    submitter = DurableJob.process(f.queue, :submitter)
    relay = DurableJob.process(f.queue, :relay)

    with_head_lock(prefix, run_stream(f, "t1"), fn lock_backend ->
      :ok = Oban.resume_queue(f.oban, queue: f.queue)
      assert_receive {^token, :before_begin, worker, writer}, 10_000

      try do
        monitor = Process.monitor(writer)
        :ok = Oban.pause_queue(f.oban, queue: f.queue)
        send(worker, {token, :begin})
        assert_receive {^token, :append_backend, ^writer, backend}, 5_000

        poll(fn ->
          TestRepo.query!(
            "select exists (select 1 from pg_stat_activity where pid = $1 and xact_start is not null and $2::int = any(pg_blocking_pids(pid)))",
            [backend, lock_backend],
            log: false
          ).rows == [[true]]
        end)

        :ok = probe.resume.()
        assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}, 5_000

        # Writer DOWN alone does not acknowledge rollback. Its actual blocked
        # PostgreSQL backend must also exit before the head can be unlocked.
        poll(fn ->
          TestRepo.query!(
            "select not exists (select 1 from pg_stat_activity where pid = $1)",
            [backend],
            log: false
          ).rows == [[true]]
        end)

        assert kinds(f.store, run_stream(f, "t1")) == ~w(accepted)
        poll(fn -> job_row(f, id) == {"scheduled", 0} end)
        assert oban_errors(f, id) == 0
      after
        :ok = probe.resume.()
        send(worker, {token, :begin})
      end
    end)

    :ok = Oban.resume_queue(f.oban, queue: f.queue)
    poll(fn -> Run.terminal?(phase(f, "t1")) end)
    records = kinds(f.store, run_stream(f, "t1"))
    assert List.last(records) == "succeeded"
    refute "attempt_failed" in records or "exhausted" in records
    poll(fn -> elem(job_row(f, id), 0) == "completed" end)
    assert {job_row(f, id), oban_errors(f, id)} == {{"completed", 1}, 0}

    lock = hold_head_lock(prefix, Run.submission_stream(f.queue), 3_000)
    # explicit deadline so the documented recovery can resubmit the same request
    t2_deadline = far()

    assert {:indeterminate, %{operation: :submit, job_key: "t2"}} =
             catching(fn -> submit(f, "t2", [1, 2, 3], fast(), t2_deadline) end)

    Task.await(lock, 20_000)

    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "t3", [3])
    {:ok, _} = relay!(f.queue)
    lock = hold_head_lock(prefix, run_stream(f, "t3"), 3_000)

    assert {:indeterminate, %{operation: :cancel, job_key: "t3"}} =
             catching(fn -> DurableJob.cancel(f.queue, "t3", "operator") end)

    Task.await(lock, 20_000)

    # Documented recovery after the locks release: re-read, then repeat the same
    # request. submit: :duplicate if the indeterminate append committed, :ok if
    # not; either way exactly one t2 submission. cancel: {:ok, :cancelled} if
    # the first cancel did not commit, {:error, {:terminal, :cancelled}} if it
    # did; either way exactly one cancelled record.
    assert match?({:ok, _}, DurableJob.status(f.queue, "t3"))
    {:ok, %{phase: t3_before}} = DurableJob.status(f.queue, "t3")
    assert t3_before in [:requested, :cancelled]
    resubmit = submit(f, "t2", [1, 2, 3], fast(), t2_deadline)
    assert match?({:ok, %{phase: :submitted}}, resubmit) or match?({:duplicate, {:ok, _}}, resubmit)

    t2_requests =
      for {"requested", %{"job_key" => "t2"}} <- records(f.store, Run.submission_stream(f.queue)),
          do: :t2

    assert t2_requests == [:t2]
    assert {:ok, %{phase: :submitted}} = DurableJob.status(f.queue, "t2")
    recancel = DurableJob.cancel(f.queue, "t3", "operator")

    assert recancel ==
             if(t3_before == :cancelled,
               do: {:error, {:terminal, :cancelled}},
               else: {:ok, :cancelled}
             )

    assert {:ok, %{phase: :cancelled}} = DurableJob.status(f.queue, "t3")
    assert Enum.count(kinds(f.store, run_stream(f, "t3")), &(&1 == "cancelled")) == 1
    assert DurableJob.process(f.queue, :submitter) == submitter
    assert DurableJob.process(f.queue, :relay) == relay
  end

  @tag timeout: 120_000
  test "DJ21c a committed attempt with a timed-out reply consumes the Run budget without running its handler",
       %{prefix: prefix} do
    probe = writer_timeout_probe(prefix, "committed", :committed)
    token = probe.token
    parent = self()

    f =
      flow(prefix, :postgres,
        store: probe.store,
        test_hook: probe.hook,
        writer_timeout_ms: 1_000,
        handler: fn input ->
          send(parent, {:unacknowledged_handler, input})
          {:ok, Enum.sum(input)}
        end
      )

    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "committed", [3], max_attempts: 1, base_backoff_ms: 0, max_backoff_ms: 0)
    {:ok, _} = relay!(f.queue)
    id = job_id(f, "committed")
    :ok = Oban.resume_queue(f.oban, queue: f.queue)
    assert_receive {^token, :before_begin, worker, writer}, 10_000

    try do
      monitor = Process.monitor(writer)
      :ok = Oban.pause_queue(f.oban, queue: f.queue)
      send(worker, {token, :begin})
      assert_receive {^token, :committed, ^writer, request}, 5_000

      # after_commit_reply is outside the real transaction. Inspect the exact
      # immutable row, including its nonce, while the Writer cannot return it.
      assert {:ok, record, _} =
               Elzoo.DurableLog.Store.read(f.store, :read_at, [request.stream, request.target])

      assert record.kind == "attempt_started"
      assert record.nonce == request.nonce
      assert Jason.decode!(record.payload)["attempt"] == 1
      assert kinds(f.store, run_stream(f, "committed")) == ~w(accepted attempt_started)
      refute_received {:unacknowledged_handler, _}
      :ok = probe.resume.()
      assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}, 5_000
      poll(fn -> job_row(f, id) == {"scheduled", 0} end)
      assert oban_errors(f, id) == 0

      :ok = Oban.resume_queue(f.oban, queue: f.queue)
      poll(fn -> Run.terminal?(phase(f, "committed")) end)
      assert phase(f, "committed") == :exhausted
      assert kinds(f.store, run_stream(f, "committed")) == ~w(accepted attempt_started exhausted)
      assert {:ok, %{attempts_made: 1, result: nil}} = DurableJob.status(f.queue, "committed")
      poll(fn -> job_row(f, id) == {"cancelled", 1} end)

      %{rows: [[errors]]} =
        TestRepo.query!("select errors from #{f.prefix}.oban_jobs where id = $1", [id], log: false)

      # Oban records a deliberate cancel as PerformError bookkeeping. It is
      # the only receipt: no timeout exception or failed provider attempt.
      assert [%{"attempt" => 1, "error" => error}] = errors

      assert error ==
               Exception.format(
                 :error,
                 Oban.PerformError.exception({Jobs.Worker, {:cancel, :exhausted}}),
                 []
               )

      refute_received {:unacknowledged_handler, _}
    after
      :ok = probe.resume.()
      send(worker, {token, :begin})
      send(writer, {token, :release_reply})
    end
  end

  test "cancel/3 validates requested_by and documents its result set", %{prefix: prefix} do
    f = flow(prefix, :postgres)
    {:ok, _} = submit(f, "c1")
    too_long = String.duplicate("x", 201)

    for bad <- [nil, :op, "", too_long, <<0xFF>>] do
      assert catching(fn -> DurableJob.cancel(f.queue, "c1", bad) end) ==
               {:error, {:invalid, :requested_by}}
    end

    assert DurableJob.cancel("nostarted", "c1", "op") == {:error, :not_started}
    assert DurableJob.cancel(f.queue, "c1", "op") == {:ok, :cancelled}
  end

  @tag timeout: 120_000
  test "cancel/3 when the Assembly's task supervisor is suspended or absent", %{prefix: prefix} do
    f = flow(prefix, :postgres)
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "ts1")
    {:ok, _} = relay!(f.queue)
    tasks = DurableJob.process(f.queue, :tasks)
    :ok = :sys.suspend(tasks)

    result =
      try do
        call = Task.async(fn -> DurableJob.cancel(f.queue, "ts1", "operator") end)
        Task.yield(call, 15_000) || Task.shutdown(call, :brutal_kill)
      after
        :sys.resume(tasks)
      end

    assert {:ok, {:indeterminate, %{operation: :cancel, job_key: "ts1"}}} = result
    # The queued start request may still run the cancel after the resume.
    poll(fn -> phase(f, "ts1") in [:requested, :cancelled] end)

    sup = DurableJob.process(f.queue, :supervisor)
    # Once :tasks is terminated it stays down (one_for_one), so child_pid is nil.
    :ok = Supervisor.terminate_child(sup, :tasks)

    try do
      assert DurableJob.cancel(f.queue, "ts1", "operator") == {:error, :unavailable}
    after
      {:ok, _} = Supervisor.restart_child(sup, :tasks)
    end
  end

  defp stopped_assembly_checks(f, key) do
    assert submit(f, "after-stop") == {:error, :not_started}
    assert DurableJob.cancel(f.queue, key, "operator") == {:error, :not_started}
    assert DurableJob.status(f.queue, key) == {:error, :not_started}
    id = job_id(f, key)
    :ok = Oban.resume_queue(f.oban, queue: f.queue)
    poll(fn -> snoozed(f, id) >= 1 end)
    refute_received {:handler_ran, _}
    assert kinds(f.store, run_stream(f, key)) == ~w(accepted)
  end

  defp lifecycle_flow(prefix, key) do
    parent = self()

    handler = fn input ->
      send(parent, {:handler_ran, input})
      {:ok, 1}
    end

    # restart: :temporary so the ExUnit test supervisor does not restart a
    # stopped or killed Assembly behind the test's back.
    f = flow(prefix, :postgres, handler: handler, restart: :temporary)
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, key)
    {:ok, _} = relay!(f.queue)
    f
  end

  test "Registration and Submitter ignore unrelated messages", %{prefix: prefix} do
    f = flow(prefix, :memory)
    owner = :persistent_term.get({DurableJob, f.queue}).owner
    submitter = DurableJob.process(f.queue, :submitter)

    for pid <- [owner, submitter] do
      before = :sys.get_state(pid)
      send(pid, {:unexpected, make_ref()})
      assert :sys.get_state(pid) == before
    end

    assert {:ok, %{phase: :submitted}} = submit(f, "after-noise")
  end

  test "direct Submitter calls refuse oversized timeouts before dispatch" do
    limit = 4_294_967_296

    assert_raise ArgumentError, fn ->
      Submitter.start_link(queue: "q", store: {Memory, %{}}, writer_timeout_ms: limit)
    end

    target = start_supervised!({Agent, fn -> nil end})
    assert_raise FunctionClauseError, fn -> Submitter.submit(target, %{}, limit) end
    assert_raise FunctionClauseError, fn -> Submitter.known?(target, "k", limit) end
  end

  test "DJ22 a normally stopped Assembly leaves no live registration", %{prefix: prefix} do
    f = lifecycle_flow(prefix, "l1")
    stop_supervised!({DurableJob, f.queue})
    stopped_assembly_checks(f, "l1")
  end

  test "DJ22b a brutally killed Assembly supervisor leaves no usable registration", %{
    prefix: prefix
  } do
    f = lifecycle_flow(prefix, "l2")
    sup = DurableJob.process(f.queue, :supervisor)
    owner = :persistent_term.get({DurableJob, f.queue}).owner
    ref = Process.monitor(sup)
    owner_ref = Process.monitor(owner)
    _ = Process.info(owner, :monitored_by)
    Process.exit(sup, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}, 5_000
    # The Registration traps exits: the supervisor's exit signal runs terminate/2.
    assert_receive {:DOWN, ^owner_ref, _, _, :killed}, 5_000
    assert :persistent_term.get({DurableJob, f.queue}, nil) == nil
    stopped_assembly_checks(f, "l2")
  end

  test "DJ22d a registration whose owner was killed without terminate is treated as absent", %{
    prefix: prefix
  } do
    f = lifecycle_flow(prefix, "l4")
    sup = DurableJob.process(f.queue, :supervisor)
    owner = :persistent_term.get({DurableJob, f.queue}).owner
    # Suspend the supervisor so it cannot restart the killed Registration,
    # kill the Registration (terminate/2 is skipped), then kill the supervisor.
    :ok = :sys.suspend(sup)
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}, 5_000
    sup_ref = Process.monitor(sup)
    Process.exit(sup, :kill)
    assert_receive {:DOWN, ^sup_ref, _, _, :killed}, 5_000
    # The stale entries are still present; only the liveness check rejects them.
    assert %{owner: ^owner} = :persistent_term.get({DurableJob, f.queue})
    assert %{owner: ^owner} = Elzoo.Jobs.runner(f.queue)
    stopped_assembly_checks(f, "l4")
  end

  test "DJ22c start, stop, start again on the same queue works", %{prefix: prefix} do
    f = flow(prefix, :postgres, restart: :temporary)
    stop_supervised!({DurableJob, f.queue})
    assert submit(f, "again") == {:error, :not_started}
    start_job(f.queue, f.store, f.oban, [])
    assert {:ok, %{phase: :submitted}} = submit(f, "again")
    {:ok, %{acked: [_]}} = relay!(f.queue)
    poll(fn -> phase(f, "again") == :succeeded end)
  end

  test "DJ12b status reads the bound job, not another job of the same Run", %{prefix: prefix} do
    f = flow(prefix, :postgres, handler: blocking_handler(self()))
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "k12b")
    {:ok, _} = relay!(f.queue)
    relayed = job_id(f, "k12b")
    :ok = Oban.cancel_job(f.oban, relayed)

    {:ok, bound} =
      Oban.insert(
        f.oban,
        Elzoo.Jobs.Worker.new(%{"v" => 1, "queue" => f.queue, "job_key" => "k12b"},
          queue: f.queue,
          schedule_in: 3_600
        )
      )

    cfg = :persistent_term.get({DurableJob, f.queue})
    job = %Oban.Job{id: bound.id, attempt: 1, args: bound.args}
    run = Task.async(fn -> Elzoo.Jobs.Worker.trapping(fn -> DurableJob.perform(cfg, job) end) end)
    assert_receive {:entered, handler, _}, 10_000
    assert {:ok, %{phase: :active, stalled: stalled}} = DurableJob.status(f.queue, "k12b")
    assert stalled == false
    send(handler, {:release, {:ok, 1}})
    assert Task.await(run) == :ok
  end

  test "DJ19 a stale pre-start execution arriving after the current attempt_started snoozes", %{
    prefix: prefix
  } do
    parent = self()

    hook = fn :before_begin, job ->
      if job.attempt == 1 do
        send(parent, {:hook, self()})
        receive do: (:go -> :ok)
      end

      :ok
    end

    f = flow(prefix, :postgres, handler: blocking_handler(parent), test_hook: hook)
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "k19")
    {:ok, _} = relay!(f.queue)
    cfg = :persistent_term.get({DurableJob, f.queue})
    id = job_id(f, "k19")

    exec = fn attempt ->
      %Oban.Job{id: id, attempt: attempt, args: %{"v" => 1, "queue" => f.queue, "job_key" => "k19"}}
    end

    run = fn job ->
      Task.async(fn -> Elzoo.Jobs.Worker.trapping(fn -> DurableJob.perform(cfg, job) end) end)
    end

    # W2 conflict path: E1 (Oban attempt 1) has folded and waits before its append.
    e1 = run.(exec.(1))
    assert_receive {:hook, e1_pid}, 5_000
    e2 = run.(exec.(2))
    assert_receive {:entered, e2_handler, _}, 5_000
    send(e1_pid, :go)
    assert {:snooze, _} = Task.await(e1)

    # A later stale execution (Oban attempt 1) arriving after attempt_started{oban_attempt: 2}.
    # It folds the newer recorded oban_attempt and never reaches the begin hook.
    late = run.(exec.(1))
    assert {:snooze, _} = Task.await(late)
    refute_received {:hook, _}

    send(e2_handler, {:release, {:ok, 3}})
    assert Task.await(e2) == :ok
    records = records(f.store, run_stream(f, "k19"))
    assert Enum.map(records, &elem(&1, 0)) == ~w(accepted attempt_started succeeded)
    assert [_, {"attempt_started", %{"attempt" => 1, "oban_attempt" => 2}}, _] = records
  end

  test "DJ20 relay skips stuck items within a page; a full page of stuck items blocks later ones",
       %{prefix: prefix} do
    foreign = fn f, key ->
      {:ok, request} = Run.request(key, [1], fast(), far(), System.os_time(:millisecond))

      {:committed, 1} =
        raw_append(f.store, run_stream(f, key), [
          {"accepted", 1, Run.encode(%{"request" => request, "submission" => "jobs/other/1/1"})}
        ])
    end

    f = flow(prefix, :postgres)
    foreign.(f, "a")
    {:ok, _} = submit(f, "a", [1])
    {:ok, _} = submit(f, "c")
    assert {:ok, %{acked: [_], skipped: [{_, :foreign_run}]}} = relay!(f.queue)
    poll(fn -> phase(f, "c") == :succeeded end)

    g = flow(prefix, :postgres, relay_limit: 2)
    foreign.(g, "a")
    foreign.(g, "b")
    {:ok, _} = submit(g, "a", [1])
    {:ok, _} = submit(g, "b", [1])
    {:ok, _} = submit(g, "c")
    assert {:ok, %{acked: [], skipped: [_, _]}} = relay!(g.queue)
    assert phase(g, "c") == :submitted
    assert oban_state(g, "c") == :absent
  end

  test "Wave 4: default DurableJob without relay_dead_letter leaves malformed submissions pending instead of silently dropping them",
       %{prefix: prefix} do
    f = flow(prefix, :memory)

    # Inject a malformed outbox item on the submission stream directly.
    fold = %{Run.store_fold() | initial: 0, reduce: fn n, _, _, _ -> n + 1 end}

    {:ok, w} =
      Writer.start_link(
        store: f.store,
        stream: Run.submission_stream(f.queue),
        fold: fold,
        limits: Run.limits()
      )

    {:committed, 1} =
      Writer.append(w, [{"requested", 1, "not-valid-json"}], [{"jobs", "not-valid-json"}])

    GenServer.stop(w)

    assert {:ok, %{acked: [], dead_lettered: [], skipped: [{_key, :malformed}]}} =
             relay!(f.queue)

    # Item remains pending for investigation/repair because no dead-letter sink was configured.
    assert {:ok, [_still_pending]} =
             Elzoo.Outbox.pending(f.store, Run.submission_stream(f.queue), 10)
  end

  # Every Run-stream read answers a full 1,000-row page one sequence further
  # on, below a far head, so the Writer's replay never ends; reads are counted.
  defmodule EndlessStore do
    @moduledoc false
    @filler List.duplicate(:filler, 999)
    @head %{revision: 1_000_000_000, low_water: 0}
    def store(counter), do: {__MODULE__, %{counter: counter}}
    def capabilities(_), do: %{append_visibility: :atomic}
    def head(_, _), do: {:ok, @head}

    def read({_, %{counter: counter}}, _stream, from, 1_000) do
      :counters.add(counter, 1, 1)
      {:ok, [%{sequence: from} | @filler], @head}
    end
  end

  # The Run Writer's head read reports itself and then waits until its process dies.
  defmodule StalledStore do
    @moduledoc false
    def store(parent), do: {__MODULE__, %{parent: parent}}
    def capabilities(_), do: %{append_visibility: :atomic}

    def head({_, %{parent: parent}}, _stream) do
      send(parent, {:stalled_head, self()})
      Process.sleep(:infinity)
    end
  end

  # The cancel task's internal {tag_ref, :started | :result, _} replies left in
  # this process's mailbox, after giving a late one time to arrive.
  defp late_replies do
    Process.sleep(500)
    {:messages, messages} = Process.info(self(), :messages)

    for {ref, tag, _} = message when is_reference(ref) and tag in [:started, :result] <- messages,
        do: message
  end

  # Runs fun with the queue's registered config replaced by cfg, then restores it.
  defp with_config(queue, cfg, fun) do
    original = :persistent_term.get({DurableJob, queue})
    :persistent_term.put({DurableJob, queue}, cfg)

    try do
      fun.()
    after
      :persistent_term.put({DurableJob, queue}, original)
    end
  end

  @tag timeout: 120_000
  test "a Run stream past the Writer's replay bound is refused for good, never snoozed", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres)
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "endless")
    {:ok, [item]} = Outbox.pending(f.store, Run.submission_stream(f.queue), 10)
    cfg = :persistent_term.get({DurableJob, f.queue})
    counter = :counters.new(1, [])
    endless = %{cfg | store: EndlessStore.store(counter)}

    job = %Oban.Job{
      id: 1,
      attempt: 1,
      args: %{"v" => 1, "queue" => f.queue, "job_key" => "endless"}
    }

    previous = Process.flag(:trap_exit, true)

    try do
      assert DurableJob.perform(endless, job) == {:cancel, :replay_too_long}
      assert :counters.get(counter, 1) == 10_000
      assert DurableJob.relay(endless, item) == {:skip, :replay_too_long}

      assert with_config(f.queue, endless, fn ->
               DurableJob.cancel(f.queue, "endless", "operator")
             end) == {:error, :replay_too_long}

      assert with_config(f.queue, endless, fn ->
               DurableJob.status(f.queue, "endless")
             end) == {:error, :replay_too_long}

      assert :counters.get(counter, 1) == 40_000
    after
      Process.flag(:trap_exit, previous)
    end
  end

  @tag timeout: 120_000
  test "a cancel whose task start times out leaves no late reply in the caller's mailbox", %{
    prefix: prefix
  } do
    f = flow(prefix, :postgres)
    :ok = Oban.pause_queue(f.oban, queue: f.queue)
    {:ok, _} = submit(f, "late-start")
    {:ok, _} = relay!(f.queue)
    tasks = DurableJob.process(f.queue, :tasks)
    :ok = :sys.suspend(tasks)

    result =
      try do
        DurableJob.cancel(f.queue, "late-start", "operator")
      after
        :sys.resume(tasks)
      end

    assert {:indeterminate, %{operation: :cancel, job_key: "late-start", cause: :timeout}} =
             result

    # The queued start request still runs the cancel after the resume, and its
    # task finishes after sending its result.
    poll(fn -> phase(f, "late-start") == :cancelled end)
    poll(fn -> Task.Supervisor.children(tasks) == [] end)
    assert late_replies() == []
  end

  @tag timeout: 120_000
  test "a cancel whose result times out leaves no reply or monitor message in the caller's mailbox",
       %{prefix: prefix} do
    f = flow(prefix, :postgres)
    cfg = :persistent_term.get({DurableJob, f.queue})
    # Result timeout: 3 * 100 + 5_000 ms.
    stalled = %{cfg | store: StalledStore.store(self()), writer_timeout: 100}
    tasks = DurableJob.process(f.queue, :tasks)

    result =
      with_config(f.queue, stalled, fn -> DurableJob.cancel(f.queue, "late-result", "operator") end)

    assert {:indeterminate, %{operation: :cancel, job_key: "late-result", cause: :timeout}} =
             result

    assert_received {:stalled_head, writer}
    poll(fn -> not Process.alive?(writer) and Task.Supervisor.children(tasks) == [] end)
    assert late_replies() == []
    refute_received {:DOWN, _, :process, _, _}
  end

  test "relay_process/1 allocates no atoms, Run.request/5 guards malformed policy/input, and reduce_run/4 rejects malformed accepted requests" do
    # 1. relay_process/1 reads config(queue) and never creates atoms for unknown or non-binary queues.
    unknown_q = "unknown-queue-#{System.unique_integer([:positive])}"
    expected_atom = "#{DurableJob}.relay.#{unknown_q}"
    assert_raise ArgumentError, fn -> String.to_existing_atom(expected_atom) end
    assert DurableJob.relay_process(unknown_q) == nil
    assert DurableJob.relay_process({:not, :binary}) == nil
    assert_raise ArgumentError, fn -> String.to_existing_atom(expected_atom) end

    # 2. Run.request/5 refuses non-keyword policy and improper input lists without raising.
    assert {:error, {:invalid, :job_key}} = Run.request(:bad_key, [1], %{max_attempts: 3}, 10, 0)
    assert {:error, {:invalid, :input}} = Run.request("k", [1 | 2], [], 10, 0)
    assert {:error, {:invalid, :max_attempts}} = Run.request("k", [1], %{max_attempts: 3}, 10, 0)
    assert {:error, {:invalid, :max_attempts}} = Run.request("k", [1], nil, 10, 0)

    assert {:error, {:invalid, :max_attempts}} =
             Run.request("k", [1], [{:max_attempts, 3} | :bad], 10, 0)

    # 3. reduce_run/4 raises ArgumentError on malformed "accepted" request maps so replay classifies :damaged.
    {:ok, valid_req} = Run.request("k1", [1, 2], [], 5_000, 1_000)

    for bad_req <- [
          %{},
          Map.delete(valid_req, "deadline_ms"),
          Map.put(valid_req, "deadline_ms", nil),
          Map.delete(valid_req, "submitted_ms"),
          Map.put(valid_req, "submitted_ms", nil),
          Map.put(valid_req, "max_attempts", "bad"),
          Map.put(valid_req, "max_attempts", 0),
          Map.put(valid_req, "base_backoff_ms", -1),
          Map.put(valid_req, "job_key", "bad/key"),
          Map.put(valid_req, "input", "not-a-list"),
          Map.put(valid_req, "input", List.duplicate(1, 65))
        ] do
      payload = Run.encode(%{"request" => bad_req, "submission" => "jobs/q/1/1"})

      assert_raise ArgumentError, fn ->
        Run.reduce_run(Run.run_fold().initial, "accepted", 1, payload)
      end
    end

    # Control: a canonical request reduces cleanly.
    ok_payload = Run.encode(%{"request" => valid_req, "submission" => "jobs/q/1/1"})
    reduced = Run.reduce_run(Run.run_fold().initial, "accepted", 1, ok_payload)
    assert reduced.phase == :requested
    assert reduced.request == valid_req
  end

  test "relay skips digest-valid outbox item with valid job_key but malformed request body without touching the Run stream",
       %{prefix: prefix} do
    f = flow(prefix, :memory)
    {:ok, valid_req} = Run.request("bad-body-job", [1], [], 5_000, 1_000)
    bad_payload = Run.encode(Map.put(valid_req, "input", List.duplicate(1, 65)))

    fold = %{Run.store_fold() | initial: 0, reduce: fn n, _, _, _ -> n + 1 end}

    {:ok, w} =
      Writer.start_link(
        store: f.store,
        stream: Run.submission_stream(f.queue),
        fold: fold,
        limits: Run.limits()
      )

    {:committed, 1} =
      Writer.append(w, [{"requested", 1, bad_payload}], [{"jobs", bad_payload}])

    GenServer.stop(w)

    assert {:ok, %{acked: [], dead_lettered: [], skipped: [{_key, :malformed}]}} =
             relay!(f.queue)

    assert {:ok, %{revision: 0}} =
             Elzoo.DurableLog.Store.read(f.store, :head, [Run.run_stream(f.queue, "bad-body-job")])
  end

  test "R12-12 & R12-8: non-binary job_key returns :not_found without crash or :indeterminate, and stopped Repo returns :unavailable",
       %{prefix: prefix} do
    f = flow(prefix, :memory)

    for bad_key <- [nil, 123, :bad, %{}, ["k"]] do
      assert {:error, :not_found} = DurableJob.status(f.queue, bad_key)
      assert {:error, :not_found} = DurableJob.cancel(f.queue, bad_key, "operator")
    end

    defmodule UnstartedDurableJobRepo do
      use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    end

    bad_queue = "unstarted-repo-#{System.unique_integer([:positive])}"
    cfg = :persistent_term.get({Elzoo.DurableJob, f.queue})

    :persistent_term.put(
      {Elzoo.DurableJob, bad_queue},
      %{cfg | queue: bad_queue, repo: UnstartedDurableJobRepo}
    )

    on_exit(fn -> :persistent_term.erase({Elzoo.DurableJob, bad_queue}) end)

    assert {:error, :unavailable} = DurableJob.status(bad_queue, "job-1")
    assert {:error, :unavailable} = DurableJob.cancel(bad_queue, "job-1", "operator")

    defmodule FaultDurableJobRepo do
      def in_transaction?, do: raise(ArgumentError, "fault durable job repo")
    end

    defmodule PrefixSpoofDurableJobRepo do
      def in_transaction?, do: raise(RuntimeError, "could not lookup Ecto repo spoof")
    end

    fault_queue = "fault-repo-#{System.unique_integer([:positive])}"
    spoof_queue = "spoof-repo-#{System.unique_integer([:positive])}"

    :persistent_term.put(
      {Elzoo.DurableJob, fault_queue},
      %{cfg | queue: fault_queue, repo: FaultDurableJobRepo}
    )

    :persistent_term.put(
      {Elzoo.DurableJob, spoof_queue},
      %{cfg | queue: spoof_queue, repo: PrefixSpoofDurableJobRepo}
    )

    on_exit(fn ->
      :persistent_term.erase({Elzoo.DurableJob, fault_queue})
      :persistent_term.erase({Elzoo.DurableJob, spoof_queue})
    end)

    assert_raise ArgumentError, "fault durable job repo", fn ->
      DurableJob.status(fault_queue, "job-1")
    end

    assert_raise RuntimeError, "could not lookup Ecto repo spoof", fn ->
      DurableJob.status(spoof_queue, "job-1")
    end
  end

  test "Run.request/5 refuses a deadline or backoff beyond 2^53; the largest accepted record fits the Store limit" do
    bound = 9_007_199_254_740_992
    huge = Integer.pow(10, 3_900)

    # Before the bound, two kinds of request were taken that could never be accepted.
    # An integer of more than 1,024 digits gives a `requested` record that the JSON
    # decoder refuses (the Relay skips its item as :malformed).
    refute match?({:ok, _}, Jason.decode(Jason.encode!(%{"deadline_ms" => huge})))

    for deadline <- [huge, -huge, bound + 1, -bound - 1] do
      assert {:error, {:invalid, :deadline_ms}} = Run.request("k", [1], [], deadline, 0)
    end

    for policy <- [
          [base_backoff_ms: 1, max_backoff_ms: huge],
          [base_backoff_ms: huge, max_backoff_ms: huge],
          [base_backoff_ms: 1, max_backoff_ms: bound + 1]
        ] do
      assert {:error, {:invalid, :backoff}} = Run.request("k", [1], policy, 10, 0)
    end

    # Integers that decode: the `requested` record of this request is within the Store's
    # limit and its `accepted` record (the request and its submission key) is over it,
    # which the Store refused as record_too_large on every Relay pass.
    wide = Integer.pow(10, 999)

    overflow = %{
      "v" => 1,
      "job_key" => "k",
      "input" => List.duplicate(-bound, 51),
      "max_attempts" => 3,
      "base_backoff_ms" => wide,
      "max_backoff_ms" => wide,
      "mode" => "redispatch_forbidden",
      "deadline_ms" => wide,
      "submitted_ms" => 0
    }

    limit = Run.limits().max_record_bytes
    assert {:ok, _} = Jason.decode(Run.encode(overflow))
    assert byte_size(Run.encode(overflow)) <= limit
    assert byte_size(Run.encode(%{"request" => overflow, "submission" => "jobs/q/1/1"})) > limit

    assert {:error, {:invalid, :backoff}} =
             Run.request(
               "k",
               overflow["input"],
               [base_backoff_ms: wide, max_backoff_ms: wide],
               wide,
               0
             )

    assert {:error, {:invalid, :deadline_ms}} = Run.request("k", overflow["input"], [], wide, 0)

    # The largest request that is accepted, with a clock within the bound (a Need of
    # now_ms): a key of 160 control characters, each six bytes in JSON, 64 inputs,
    # maximum-width integers and a future deadline. Its `accepted` record fits Run.limits/0.
    key = String.duplicate(<<1>>, 160)
    policy = [max_attempts: 20, base_backoff_ms: bound, max_backoff_ms: bound]

    assert {:ok, request} =
             Run.request(key, List.duplicate(-bound, 64), policy, -bound + 1, -bound)

    submission =
      Elzoo.DurableLog.Codec.item_key(
        Run.submission_stream(String.duplicate("q", 32)),
        9_223_372_036_854_775_807,
        1
      )

    accepted = Run.encode(%{"request" => request, "submission" => submission})
    assert byte_size(accepted) == 2_411
    assert byte_size(accepted) <= limit
  end

  test "start_link/1 refuses a writer_timeout_ms whose longest wait is not a valid timer value" do
    queue = "wtq#{System.unique_integer([:positive])}"
    opts = [queue: queue, store: {:m, %{}}, repo: TestRepo, oban: :o]

    # 3 rounds and a 5_000 ms margin: 1_431_654_098 is the largest value that keeps
    # the wait at or below 4_294_967_295 ms. Above it, submit/5 raised after its send.
    for bad <- [1_431_654_099, 2_000_000_000, 0, -1, :infinity, 1.5, nil] do
      assert_raise ArgumentError, "invalid writer_timeout_ms", fn ->
        DurableJob.start_link(opts ++ [writer_timeout_ms: bad])
      end
    end

    assert DurableJob.process(queue, :supervisor) == nil
  end

  test "issue #1765: start_link/1 allocates zero per-queue atoms and status/2 paginates >1,000 Run events",
       %{prefix: prefix} do
    # 1. Invalid start_link opts fail before allocating any per-queue atom.
    bad_queue = "noatomq#{System.unique_integer([:positive])}"

    for bad_opts <- [
          %{queue: bad_queue},
          [queue: "INVALID", store: {:m, %{}}, repo: TestRepo, oban: :o]
        ] do
      assert_raise ArgumentError, fn -> DurableJob.start_link(bad_opts) end
    end

    assert_raise KeyError, fn -> DurableJob.start_link(queue: bad_queue) end

    for role <- [:supervisor, :tasks, :submitter, :relay] do
      assert_raise ArgumentError, fn ->
        String.to_existing_atom("#{DurableJob}.#{role}.#{bad_queue}")
      end
    end

    # 2. Starting a live queue allocates zero per-queue role atoms and rejects duplicate start_link.
    f = flow(prefix, :memory)

    for role <- [:supervisor, :tasks, :submitter, :relay] do
      assert_raise ArgumentError, fn ->
        String.to_existing_atom("#{DurableJob}.#{role}.#{f.queue}")
      end
    end

    sup = DurableJob.process(f.queue, :supervisor)
    assert is_pid(sup)

    assert {:error, {:already_started, ^sup}} =
             DurableJob.start_link(
               queue: f.queue,
               store: f.store,
               repo: TestRepo,
               oban: f.oban
             )

    # Stopping Registration under :one_for_one keeps the Supervisor and Relay alive, so duplicate
    # start_link/1 still returns {:error, {:already_started, sup}}; stopping the Supervisor frees it.
    relay_pid = DurableJob.process(f.queue, :relay)
    assert is_pid(relay_pid)
    :ok = Supervisor.terminate_child(sup, Elzoo.DurableJob.Registration)
    assert DurableJob.status(f.queue, "any") == {:error, :not_started}
    assert Process.alive?(sup)
    assert Process.alive?(relay_pid)

    assert {:error, {:already_started, ^sup}} =
             DurableJob.start_link(
               queue: f.queue,
               store: f.store,
               repo: TestRepo,
               oban: f.oban
             )

    {:ok, _} = Supervisor.restart_child(sup, Elzoo.DurableJob.Registration)

    # 3. status/2 paginates >1,000 events up to head.revision instead of truncating at 1,000.
    key = "long-run"
    stream = Run.run_stream(f.queue, key)
    {:ok, req} = Run.request(key, [40, 2], [], 9_999_999_999_999, 1_000)

    {:ok, w} =
      Writer.start_link(
        store: f.store,
        stream: stream,
        fold: Run.run_fold(),
        limits: Run.limits()
      )

    {:committed, 1} =
      Writer.append(w, [
        {"accepted", 1, Run.encode(%{"request" => req, "submission" => "jobs/#{f.queue}/1/1"})}
      ])

    for attempt <- 1..505 do
      {:committed, _} =
        Writer.append(w, [
          {"attempt_started", 1,
           Run.encode(%{"attempt" => attempt, "oban_job_id" => 1, "oban_attempt" => attempt})},
          {"attempt_failed", 1, Run.encode(%{"attempt" => attempt, "class" => "transient"})}
        ])
    end

    {:committed, _} =
      Writer.append(w, [
        {"attempt_started", 1,
         Run.encode(%{"attempt" => 506, "oban_job_id" => 1, "oban_attempt" => 506})},
        {"succeeded", 1, Run.encode(%{"attempt" => 506, "result" => 42})}
      ])

    GenServer.stop(w)
    {:ok, head} = Elzoo.DurableLog.Store.read(f.store, :head, [stream])
    assert head.revision == 1_013

    assert {:ok, %{phase: :succeeded, attempts_made: 506, result: 42, stalled: false}} =
             DurableJob.status(f.queue, key)

    # 4. Once the original Supervisor exits, :global registration is cleaned up and restart succeeds.
    stop_supervised!({DurableJob, f.queue})
    refute Process.alive?(sup)
    assert DurableJob.process(f.queue, :supervisor) == nil
    assert :global.whereis_name({DurableJob, node(), f.queue}) == :undefined

    start_job(f.queue, f.store, f.oban, [])
    new_sup = DurableJob.process(f.queue, :supervisor)
    assert is_pid(new_sup) and new_sup != sup
    assert {:ok, %{phase: :succeeded, result: 42}} = DurableJob.status(f.queue, key)

    stop_supervised!({DurableJob, f.queue})
    assert :global.whereis_name({DurableJob, node(), f.queue}) == :undefined
  end
end
