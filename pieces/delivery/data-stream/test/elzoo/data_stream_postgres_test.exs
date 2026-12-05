# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/data_stream_test_helper.exs", __DIR__)

defmodule Elzoo.DataStream.SqlRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.DataStream.SqlMigration do
  use Ecto.Migration
  def up, do: Elzoo.DurableLog.Postgres.Migration.up()
end

defmodule Elzoo.DataStream.PostgresTest do
  use ExUnit.Case, async: false
  alias Elzoo.DataStream, as: Stream
  alias Elzoo.DataStream.{AdmissionSweep, Fixture, Peer, SqlRepo, SqlMigration, TestBinding}
  alias Elzoo.DurableLog.{Postgres, Store}
  alias Ecto.Adapters.SQL

  setup do
    for app <- [:req, :ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)

    url =
      System.get_env("ELZOO_TEST_DATABASE_URL") ||
        raise "disposable ELZOO_TEST_DATABASE_URL required (never skipped)"

    expected = URI.parse(url)
    {:ok, repo} = SqlRepo.start_link(url: url, pool_size: 6, log: false)
    Process.unlink(repo)
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
    # Read-only identification first, then fail closed before schema effects.
    identity =
      SQL.query!(
        SqlRepo,
        "SELECT current_database(),current_user,inet_server_port(),current_setting('fsync'),current_setting('synchronous_commit')",
        [],
        log: false
      ).rows

    user = expected.userinfo |> String.split(":", parts: 2) |> hd()

    assert [[database, ^user, port, "on", "on"]] = identity
    assert database == String.trim_leading(expected.path, "/")
    assert port in 1..65_535

    prefix = "stream_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    SQL.query!(SqlRepo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)
    :ok = Ecto.Migrator.up(SqlRepo, 1, SqlMigration, prefix: prefix, log: false)
    mode = :ets.new(:data_stream_sql_mode, [:public])
    :ets.insert(mode, {:mode, :normal})
    parent = self()

    dispatch = fn op, req, run ->
      m = :ets.lookup_element(mode, :mode, 2)
      result = run.()

      cond do
        m == :lost_dispatch_checkpoint and op == :put_checkpoint and req.target == 2 ->
          {:error, :lost_reply}

        m == :lost_settlement and op == :append and req.target == 3 ->
          {:error, :lost_reply}

        m == :block_dispatch_checkpoint and op == :put_checkpoint and req.target == 2 ->
          send(parent, {:blocked_sql, self(), req.stream})

          receive do
            :release -> result
          end

        match?({:hold_admission, _, _, _}, m) and op == :put_checkpoint and req.target == 1 ->
          {:hold_admission, stream, key, checkpoint} = m

          if req.stream == stream,
            do: hold_admission_checkpoint(parent, key, stream, checkpoint, result),
            else: result

        true ->
          result
      end
    end

    store =
      Postgres.store(SqlRepo,
        prefix: prefix,
        fold: Elzoo.EffectIntent.fold(TestBinding),
        limits: Elzoo.EffectIntent.limits(),
        test_dispatch: dispatch
      )

    host_store =
      Postgres.store(SqlRepo,
        prefix: prefix,
        fold: Elzoo.EffectIntent.StoreHost.fold(),
        limits: Elzoo.EffectIntent.StoreHost.limits()
      )

    host =
      {Elzoo.EffectIntent.StoreHost,
       %{store: host_store, authorize: fn _, g -> if g == 0, do: :fresh, else: {:recovered, g} end}}

    settings = [
      tenant: "tenant-test",
      binding: TestBinding,
      store: store,
      host: host,
      credentials: fn -> {:ok, "test-key"} end,
      models: ["claude-sonnet-5"],
      total_timeout_ms: 3_000,
      receive_timeout_ms: 1_000,
      ack_timeout_ms: 500
    ]

    on_exit(fn ->
      SQL.query!(SqlRepo, "DROP SCHEMA #{Postgres.identifier(prefix)} CASCADE", [], log: false)
    end)

    %{settings: settings, mode: mode, store: store}
  end

  test "durable completed stream is fenced after local forgetting and recovered activation", c do
    peer = Peer.start(self(), fn mod, s -> Peer.response(mod, s, Fixture.complete()) end)
    {:ok, owner} = Stream.__start_loopback__(c.settings, peer.origin)
    effect = Fixture.effect()
    sink = &Fixture.ack/1
    {:ok, h} = Stream.start(owner, effect, sink)
    t = Fixture.terminal(h)
    assert t.delivery_complete and t.intent_confirmation == :confirmed
    assert_receive {:stream_request, _, _, _, _}, 2_000
    stream = Elzoo.EffectIntent.Model.stream(t.correlation.intent_key)
    assert {:ok, %{revision: 3}} = Store.read(c.store, :head, [stream])
    assert {:ok, :closed} = Stream.close(owner, h)
    {:ok, h2} = Stream.start(owner, effect, sink)
    t2 = Fixture.terminal(h2)
    assert t2.reason == :intent_unavailable and t2.intent_confirmation == :unconfirmed
    assert t2.correlation.attempt_id == t.correlation.attempt_id
    refute_receive {:stream_request, _, _, _, _}, 20
    GenServer.stop(owner)
  end

  test "lost dispatched checkpoint acknowledgement never launches HTTP; recovery cannot resend",
       c do
    :ets.insert(c.mode, {:mode, :lost_dispatch_checkpoint})
    peer = Peer.start(self(), fn mod, s -> Peer.response(mod, s, Fixture.complete()) end)
    {:ok, owner} = Stream.__start_loopback__(c.settings, peer.origin)
    effect = Fixture.effect()
    sink = &Fixture.ack/1
    {:ok, h} = Stream.start(owner, effect, sink)
    t = Fixture.terminal(h)
    assert t.reason == :intent_unavailable
    assert t.intent_confirmation == :unconfirmed
    stream = Elzoo.EffectIntent.Model.stream(t.correlation.intent_key)
    assert {:ok, %{sequence: 2}} = Store.read(c.store, :latest_checkpoint, [stream, 1])
    assert {:ok, :closed} = Stream.close(owner, h)
    :ets.insert(c.mode, {:mode, :normal})
    {:ok, h2} = Stream.start(owner, effect, sink)
    assert Fixture.terminal(h2).reason == :intent_unavailable
    refute_receive {:stream_request, _, _, _, _}, 20
    GenServer.stop(owner)
  end

  test "local complete survives indeterminate settlement with provider usage unaltered", c do
    :ets.insert(c.mode, {:mode, :lost_settlement})
    peer = Peer.start(self(), fn mod, s -> Peer.response(mod, s, Fixture.complete()) end)
    {:ok, owner} = Stream.__start_loopback__(c.settings, peer.origin)
    {:ok, h} = Stream.start(owner, Fixture.effect(), &Fixture.ack/1)
    t = Fixture.terminal(h)
    assert t.delivery_complete and t.source_complete and t.intent_confirmation == :unconfirmed
    assert {:provider_reported, u} = t.incurred_usage
    assert Elzoo.AiModel.Usage.amount(u, :output_tokens) == 5
    GenServer.stop(owner)
  end

  test "session death after the winning finish ack preserves the committed delivery fact", c do
    :ets.insert(c.mode, {:mode, :lost_settlement})
    peer = Peer.start(self(), fn mod, s -> Peer.response(mod, s, Fixture.complete()) end)
    {:ok, owner} = Stream.__start_loopback__(c.settings, peer.origin)
    {:ok, h} = Stream.start(owner, Fixture.effect(), &Fixture.ack/1)
    await_delivery(owner, h)
    assert {:ok, :already_terminal} = Stream.cancel(owner, h)
    e = :sys.get_state(owner).entries[h.ref]
    assert Process.alive?(e.session)
    Process.exit(e.session, :kill)
    t = Fixture.terminal(h)
    assert t.status == :complete and t.reason == :completed and t.delivery_complete
    assert t.source_complete and t.intent_confirmation == :unconfirmed
    assert {:provider_reported, u} = t.incurred_usage
    assert Elzoo.AiModel.Usage.amount(u, :output_tokens) == 5
    refute Process.alive?(e.sup)
    GenServer.stop(owner)
  end

  defp await_delivery(owner, h, n \\ 100)
  defp await_delivery(_owner, _h, 0), do: flunk("finish never committed")

  defp await_delivery(owner, h, n) do
    case Stream.status(owner, h) do
      {:ok, %{delivery_complete: true}} ->
        :ok

      _ ->
        receive do
        after
          10 -> await_delivery(owner, h, n - 1)
        end
    end
  end

  test "blocked acknowledged-write path spends D, cleanup keeps accepted SQL writes unknown", c do
    :ets.insert(c.mode, {:mode, :block_dispatch_checkpoint})
    peer = Peer.start(self(), fn mod, s -> Peer.response(mod, s, Fixture.complete()) end)

    settings =
      Keyword.merge(c.settings, total_timeout_ms: 150, receive_timeout_ms: 100, ack_timeout_ms: 100)

    # D starts with the session, and the blocked checkpoint write comes after
    # SQL work of the intent. A sample whose D ends before that write says
    # nothing about the blocked path: it is inconclusive, never a pass. A
    # repeated key is fenced, so each sample has its own.
    keys = for n <- 1..5, do: "logical-#{n}"

    conclusive =
      Enum.find(keys, fn key ->
        {:ok, owner} = Stream.__start_loopback__(settings, peer.origin)
        effect = Fixture.effect(%{"idempotency_key" => key})
        # The block report names the intent stream, which is one per key.
        identity = [settings[:tenant], "workspace-test", "stream-test", "generate_stream", key]
        stream = Elzoo.EffectIntent.Model.stream(Elzoo.EffectIntent.Model.key(identity))
        {:ok, h} = Stream.start(owner, effect, &Fixture.ack/1)
        t = Fixture.terminal(h)

        # Only a registered intent process reaches the blocked write, and the
        # session settles only after that process is down. So the block report
        # of this sample, if one was sent, is in the mailbox before its terminal.
        blocked =
          receive do
            {:blocked_sql, worker, ^stream} ->
              assert t.reason == :timeout
              refute Process.alive?(worker)
              true
          after
            0 ->
              # D that ends while the intent is admitted is a timeout as well.
              assert t.reason == :timeout
              false
          end

        # A sample accepts only its own report. Any other report is a fault.
        refute_receive {:blocked_sql, _, _}, 0
        refute_receive {:stream_request, _, _, _, _}, 0
        GenServer.stop(owner)
        blocked
      end)

    assert conclusive,
           "inconclusive samples #{Enum.join(keys, ", ")}: none reached the blocked checkpoint write"
  end

  @admission_steps Enum.to_list(-300..1_300//100)
  @sweep_budget_ms 30_000
  @cleanup_allowance_ms 2_000

  @tag :admission_sweep
  test "lifetime_end_during_admission: D that ends while the intent is admitted gives timeout", c do
    settings =
      Keyword.merge(c.settings, total_timeout_ms: 150, receive_timeout_ms: 100, ack_timeout_ms: 100)

    # A healthy first pass spends about 17 * 150 ms on stream lifetimes.
    # The shared cutoff leaves room for missed bins and SQL scheduling.
    # An in-flight sample may finish cleanup for up to 2 s after its earlier
    # lifetime or sweep cutoff. Only observations within the sweep count.
    clock = fn -> System.monotonic_time(:millisecond) end
    started = clock.()

    result =
      AdmissionSweep.run(@admission_steps, @sweep_budget_ms, clock, fn step, attempt, cutoff ->
        sweep_sample(settings, c.mode, step, attempt, cutoff)
      end)

    assert result == :ok, "admission sweep: #{inspect(result)}"

    IO.puts(
      "DATA_STREAM_ADMISSION_SWEEP #{length(@admission_steps)} steps in #{clock.() - started} ms"
    )
  end

  @tag :admission_sweep
  test "admission sweep retries missing steps in rounds and can succeed on attempt eleven" do
    step = 500
    second = 700

    {result, visits} =
      controlled_sweep(40, fn
        ^step, attempt when attempt < 11 -> {:timeout, :missed}
        ^second, 1 -> {:timeout, :missed}
        step, _attempt -> {:timeout, covered_sample(step)}
      end)

    assert result == :ok

    assert visits ==
             Enum.map(@admission_steps, &{&1, 1}) ++
               [{step, 2}, {second, 2}] ++ Enum.map(3..11, &{step, &1})
  end

  @tag :admission_sweep
  test "admission sweep reports every missing step and never credits an unobserved cleanup" do
    {result, visits} =
      controlled_sweep(20, fn
        500, _ ->
          {:timeout, %{deadline: 10_000, held: 9_900, release: nil, stopped_while_held: nil}}

        700, _ ->
          {:timeout, :missing_checkpoint}

        step, _ ->
          {:timeout, covered_sample(step)}
      end)

    assert {:exhausted,
            [
              {500, %{attempts: 3, timing: %{stopped_while_held: nil}}},
              {700, %{attempts: 2, timing: :missing_checkpoint}}
            ]} = result

    assert visits == Enum.map(@admission_steps, &{&1, 1}) ++ [{500, 2}, {700, 2}, {500, 3}]
  end

  @tag :admission_sweep
  test "admission sweep rejects an unexpected reason on a timing miss" do
    {result, visits} = controlled_sweep(40, fn _, _ -> {:intent_unavailable, :missed} end)
    assert {:unexpected_terminal, -300, 1, :intent_unavailable, :missed} = result
    assert visits == [{-300, 1}]
  end

  @tag :admission_sweep
  test "an otherwise conclusive result at the cutoff cannot complete the sweep" do
    {result, visits} = controlled_sweep(17, fn step, _ -> {:timeout, covered_sample(step)} end)

    assert {:exhausted, [{1_300, %{attempts: 1, timing: {:sample_cutoff, _}}}]} = result
    assert visits == Enum.map(@admission_steps, &{&1, 1})
  end

  defp controlled_sweep(budget, sample) do
    {:ok, driven} = Agent.start_link(fn -> [] end)
    clock = fn -> Agent.get(driven, &length/1) end

    result =
      AdmissionSweep.run(@admission_steps, budget, clock, fn step, attempt, _cutoff ->
        outcome = sample.(step, attempt)
        Agent.update(driven, &[{step, attempt} | &1])
        outcome
      end)

    visits = Agent.get(driven, &Enum.reverse/1)
    Agent.stop(driven)
    {result, visits}
  end

  defp covered_sample(step), do: %{deadline: 10_000, release: 10_000 + step}

  defp sweep_sample(settings, mode, step, attempt, cutoff) do
    with_admission_sample(settings, mode, "sweep-#{step}-#{attempt}", cutoff, fn sample ->
      observe_sweep_sample(sample, step, cutoff, :release)
    end)
  end

  defp observe_sweep_sample(sample, step, cutoff, action) do
    deadline = sample_deadline(sample.entry.session, sample.observe_until)
    stream_cutoff = min(cutoff, deadline || now_ms())

    case await_checkpoint(sample, remaining_ms(stream_cutoff)) do
      {:held, worker, _held_at} when is_integer(deadline) ->
        case action do
          :release ->
            send(worker, {:admission_release, sample.key, deadline * 1_000 + step, :return})

          :park ->
            send(worker, {:admission_release, sample.key, now_us(), :park})

          :stall_session ->
            :ok = :sys.suspend(sample.entry.session, remaining_ms(sample.observe_until))
        end

      _ ->
        :ok
    end

    case await_sample_terminal(sample) do
      {:ok, terminal} ->
        timing = checkpoint_timing(sample, deadline)
        refute Process.alive?(sample.entry.sup)

        if step >= 0 do
          peer = sample.peer.id

          refute_receive {:stream_request, ^peer, _, _, _},
                         min(20, remaining_ms(sample.observe_until))
        end

        assert_sample_terminal(sample, terminal)
        {terminal.reason, timing}

      :missing ->
        {:inconclusive, {:terminal_cutoff, checkpoint_state(sample)}}
    end
  end

  defp checkpoint_timing(sample, deadline) do
    case checkpoint_state(sample) do
      :missing_checkpoint ->
        :missing_checkpoint

      %{worker: worker, bootstrap: bootstrap} = held ->
        events =
          case sample_trace_events(sample.trace, sample.observe_until) do
            {:ok, events} -> events
            {:timeout, _partial} -> []
          end

        supervisor = sample.entry.sup
        session = sample.entry.session

        release =
          Enum.find_value(events, fn
            {:trace_ts, ^worker, :return_from, {Postgres, :put_checkpoint, 2}, {:committed, 1}, at} ->
              at

            _ ->
              nil
          end)

        left_hold =
          Enum.any?(events, fn
            {:trace_ts, ^worker, :return_from, {__MODULE__, :hold_admission_checkpoint, 5}, _, _} ->
              true

            _ ->
              false
          end)

        cleanup =
          Enum.find_value(events, fn
            {:trace_ts, source, :call, {:erlang, :exit, [^bootstrap, :kill]}, at}
            when source in [supervisor, session] ->
              at

            _ ->
              nil
          end)

        self_abort =
          Enum.any?(events, fn
            {:trace_ts, ^worker, :call, {:erlang, :exit, [^worker, :kill]}, _} -> true
            _ -> false
          end)

        worker_exit = traced_exit(events, worker)
        bootstrap_exit = traced_exit(events, bootstrap)

        stopped_while_held =
          with false <- left_hold or self_abort,
               nil <- release,
               cleanup when is_integer(cleanup) and is_integer(deadline) <- cleanup,
               true <- to_microsecond(cleanup) >= deadline * 1_000,
               {:killed, bootstrap_at} when bootstrap_at >= cleanup <- bootstrap_exit,
               {:killed, worker_at} when worker_at >= bootstrap_at <- worker_exit do
            {:killed, to_microsecond(worker_at)}
          else
            _ -> nil
          end

        %{
          deadline: if(deadline, do: deadline * 1_000),
          held: held.at,
          attempted_release: held.attempted_release,
          release: if(release, do: to_microsecond(release)),
          stopped_while_held: stopped_while_held,
          worker_exit: worker_exit,
          cleanup_signal: cleanup
        }
    end
  end

  defp checkpoint_state(sample) do
    case :ets.lookup(sample.checkpoint, sample.key) do
      [{_key, worker, bootstrap, held_at, attempted_release}] ->
        %{worker: worker, bootstrap: bootstrap, at: held_at, attempted_release: attempted_release}

      [] ->
        :missing_checkpoint
    end
  end

  defp traced_exit(events, pid) do
    Enum.find_value(events, fn
      {:trace_ts, ^pid, :exit, reason, at} -> {reason, at}
      _ -> nil
    end)
  end

  defp to_microsecond(value), do: System.convert_time_unit(value, :native, :microsecond)

  @tag :admission_sweep
  test "admission failure prioritizes an expired lifetime before the real deadline message", c do
    for {phase, expected} <- [running: :intent_unavailable, expired: :timeout] do
      settings = Keyword.put(c.settings, :total_timeout_ms, 8_000)

      assert {^expected, :observed} =
               with_admission_sample(
                 settings,
                 c.mode,
                 "failure-#{phase}",
                 now_ms() + 8_000,
                 fn sample ->
                   assert {:held, worker, held_at} = await_checkpoint(sample, 5_000)
                   session = sample.entry.session
                   original = :sys.get_state(session)
                   assert original.prepared.deadline > now_ms()
                   assert original.phase != :stopping
                   assert is_pid(original.bootstrap)

                   expired_deadline =
                     if phase == :expired do
                       hold(held_at + 2_000)
                       deadline = now_ms() - 1
                       assert held_at < deadline * 1_000
                       :sys.replace_state(session, &put_in(&1.prepared.deadline, deadline))
                       deadline
                     end

                   assert 1 == :erlang.trace(session, true, [:receive, {:tracer, self()}])
                   send(worker, {:admission_abort, sample.key})

                   terminal = Fixture.terminal(sample.handle, 5_000)
                   assert now_ms() < original.prepared.deadline
                   token = original.token
                   bootstrap = original.bootstrap

                   assert_receive {:trace, ^session, :receive,
                                   {:DOWN, _, :process, ^bootstrap, :killed}}

                   refute_receive {:trace, ^session, :receive, {:deadline, ^token}}, 0
                   assert_sample_terminal(sample, terminal)
                   assert terminal.reason == expected

                   if phase == :expired do
                     timing = checkpoint_timing(sample, expired_deadline)
                     assert {:killed, _} = timing.worker_exit
                     refute timing.stopped_while_held
                     refute AdmissionSweep.covered?(0, timing)
                   end

                   peer = sample.peer.id
                   refute_receive {:stream_request, ^peer, _, _, _}, 20
                   refute Process.alive?(worker)
                   refute Process.alive?(sample.entry.sup)
                   {terminal.reason, :observed}
                 end
               )
    end
  end

  @tag :admission_sweep
  test "a parked checkpoint reply earns no release credit", c do
    settings = Keyword.put(c.settings, :total_timeout_ms, 1_000)
    cutoff = now_ms() + 1_000

    assert {:timeout, timing} =
             with_admission_sample(settings, c.mode, "parked-reply", cutoff, fn sample ->
               observe_sweep_sample(sample, -300, cutoff, :park)
             end)

    assert is_integer(timing.attempted_release)
    assert timing.attempted_release < timing.deadline
    assert timing.release == nil
    refute AdmissionSweep.covered?(timing.attempted_release - timing.deadline, timing)
    assert {:killed, stopped_at} = timing.stopped_while_held
    assert stopped_at >= timing.deadline
    assert AdmissionSweep.covered?(0, timing)
  end

  @tag :admission_sweep
  test "a stalled sample at the cutoff reports every pending step and reaps its custody", c do
    settings = Keyword.put(c.settings, :total_timeout_ms, 1_000)

    assert {:exhausted,
            [
              {0, %{attempts: 1, timing: {:terminal_cutoff, %{worker: worker}}}},
              {100, %{attempts: 0, timing: :not_attempted}},
              {200, %{attempts: 0, timing: :not_attempted}}
            ]} =
             AdmissionSweep.run([0, 100, 200], 1_000, &now_ms/0, fn step, 1, cutoff ->
               with_admission_sample(settings, c.mode, "stalled-session", cutoff, fn sample ->
                 send(
                   self(),
                   {:stalled_custody, sample.handle.owner, sample.peer.pid, sample.entry}
                 )

                 observe_sweep_sample(sample, step, cutoff, :stall_session)
               end)
             end)

    assert_receive {:stalled_custody, owner, peer, %{session: session, sup: supervisor}}
    refute Enum.any?([owner, peer, session, supervisor, worker], &Process.alive?/1)
  end

  @tag :admission_sweep
  test "an owner snapshot timeout reaps the unobserved admission custody", c do
    settings = Keyword.put(c.settings, :total_timeout_ms, 1_000)
    cutoff = now_ms() + 1_000

    assert {:inconclusive, {:admission_unobserved, :unavailable}} =
             with_admission_sample(
               settings,
               c.mode,
               "unobserved-admission",
               cutoff,
               fn _ -> flunk("a suspended owner supplied its state") end,
               before_snapshot: fn owner, sample ->
                 assert {:held, worker, _} = await_checkpoint(sample, remaining_ms(cutoff))
                 %{entries: entries} = sample_state(owner, cutoff)
                 assert [%{session: session, sup: supervisor}] = Map.values(entries)
                 assert :erlang.suspend_process(session)
                 assert :erlang.suspend_process(owner)

                 send(
                   self(),
                   {:unobserved_custody, [owner, sample.peer.pid, session, supervisor, worker]}
                 )
               end
             )

    assert_receive {:unobserved_custody, processes}
    refute Enum.any?(processes, &Process.alive?/1)
  end

  defp assert_sample_terminal(sample, terminal) do
    # Fixture.terminal/2 receives only this handle. Its owner entry binds
    # that handle to the same logical identity as the checkpoint and peer.
    # Admission can time out before it populates the optional correlation.
    assert sample.entry.logical_ref == sample.key
    assert terminal.correlation == :absent or terminal.correlation.intent_key == sample.intent_key
  end

  defp with_admission_sample(settings, mode, name, cutoff, run, options \\ []) do
    key = name <> "-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    identity = [settings[:tenant], "workspace-test", "stream-test", "generate_stream", key]
    intent_key = Elzoo.EffectIntent.Model.key(identity)
    stream = Elzoo.EffectIntent.Model.stream(intent_key)
    checkpoint = :ets.new(:admission_checkpoint, [:public])
    cleanup_until = min(cutoff, now_ms() + settings[:total_timeout_ms]) + @cleanup_allowance_ms
    # Keep the final 200 ms for test-owned process reaping if terminal or
    # trace observation exhausts the sample's allowance.
    observe_until = cleanup_until - 200
    :ets.insert(mode, {:mode, {:hold_admission, stream, key, checkpoint}})
    peer = Peer.start(self(), fn mod, socket -> Peer.response(mod, socket, Fixture.complete()) end)

    try do
      {:ok, owner} = Stream.__start_loopback__(settings, peer.origin)
      trace = start_sample_trace(owner)

      sample = %{
        key: key,
        intent_key: intent_key,
        stream: stream,
        peer: peer,
        checkpoint: checkpoint,
        observe_until: observe_until,
        trace: trace
      }

      result =
        try do
          sample_result(owner, sample, cutoff, cleanup_until, run, options)
        catch
          kind, reason ->
            reap_unobserved([owner], trace, cleanup_until)
            :erlang.raise(kind, reason, __STACKTRACE__)
        after
          reap_if_live(owner)
          :trace.session_destroy(trace)
        end

      case Peer.stop(peer, remaining_ms(cleanup_until)) do
        :ok -> result
        {:error, reason} -> {:inconclusive, {:cleanup_cutoff, reason, result}}
      end
    after
      :ets.insert(mode, {:mode, :normal})
      :ets.delete(checkpoint)
      Peer.stop(peer, remaining_ms(cleanup_until))
    end
  end

  defp sample_result(owner, sample, cutoff, cleanup_until, run, options) do
    if now_ms() >= cutoff do
      {:inconclusive, :admission_cutoff}
    else
      effect = Fixture.effect(%{"idempotency_key" => sample.key})

      before_snapshot = Keyword.get(options, :before_snapshot, fn _, _ -> :ok end)

      with {:ok, handle} <- Stream.start(owner, effect, &Fixture.ack/1),
           _ <- before_snapshot.(owner, sample),
           %{entries: entries} <- sample_state(owner, sample.observe_until),
           {:ok, entry} <- Map.fetch(entries, handle.ref) do
        sample = Map.merge(sample, %{handle: handle, entry: entry})

        try do
          outcome = run.(sample)

          case close_sample(owner, sample, cleanup_until, outcome) do
            :ok -> outcome
            {:error, roles} -> {:inconclusive, {:cleanup_cutoff, roles, outcome}}
          end
        after
          processes = sample_processes(owner, sample)
          for {_role, pid} <- processes, do: reap_if_live(pid)
          for {_role, pid} <- processes, do: stopped?(pid, cleanup_until)
        end
      else
        result ->
          timing = {:admission_unobserved, result}

          case reap_unobserved([owner], sample.trace, cleanup_until) do
            :ok -> {:inconclusive, timing}
            {:error, cause} -> {:inconclusive, {:cleanup_cutoff, cause, timing}}
          end
      end
    end
  end

  # The owner inherits tracing down its process tree before admission. Once
  # a known parent is down, flush its spawn traces before deciding whether
  # any child remains. Repeat after stopping newly discovered children.
  defp reap_unobserved(pids, trace, cutoff) do
    Enum.each(pids, &reap_if_live/1)
    down? = Enum.all?(pids, &stopped?(&1, cutoff))
    {delivery, events} = sample_trace_events(trace, cutoff)
    children = for {:trace_ts, _, :spawn, child, _, _} <- events, Process.alive?(child), do: child

    cond do
      not down? or delivery == :timeout ->
        Enum.each(children, &reap_if_live/1)
        {:error, :unobserved_custody}

      children == [] ->
        :ok

      true ->
        reap_unobserved(children, trace, cutoff)
    end
  end

  defp close_sample(owner, sample, cutoff, {reason, _timing}) do
    processes = sample_processes(owner, sample)

    # After a terminal report, only the owner normally remains. A missed
    # terminal observation cannot advance the sweep and reaps the sample.
    live_children =
      Enum.filter(tl(processes), fn {_role, pid} -> is_pid(pid) and Process.alive?(pid) end)

    if live_children != [] do
      Enum.each(processes, fn {_role, pid} -> reap_if_live(pid) end)
    else
      try do
        GenServer.stop(owner, :normal, remaining_ms(cutoff))
      catch
        :exit, _ -> reap_if_live(owner)
      end
    end

    case Enum.reject(processes, fn {_role, pid} -> stopped?(pid, cutoff) end) do
      [] when reason != :inconclusive and live_children != [] ->
        {:error, Enum.map(live_children, &elem(&1, 0))}

      [] ->
        :ok

      live ->
        {:error, Enum.map(live, &elem(&1, 0))}
    end
  end

  defp sample_processes(owner, sample) do
    custody = [owner: owner, session: sample.entry.session, supervisor: sample.entry.sup]

    case checkpoint_state(sample) do
      %{worker: worker, bootstrap: bootstrap} ->
        custody ++ [bootstrap: bootstrap, checkpoint: worker]

      :missing_checkpoint ->
        custody
    end
  end

  defp reap_if_live(pid) do
    if is_pid(pid) and Process.alive?(pid) do
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end
  end

  defp stopped?(nil, _cutoff), do: true

  defp stopped?(pid, cutoff) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> true
    after
      remaining_ms(cutoff) ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  defp await_checkpoint(sample, timeout) do
    receive do
      {:admission_held, key, stream, worker, held_at}
      when key == sample.key and stream == sample.stream ->
        {:held, worker, held_at}
    after
      timeout -> :missing
    end
  end

  defp await_sample_terminal(sample) do
    receive do
      {:data_stream_terminal, ref, terminal} when ref == sample.handle.ref -> {:ok, terminal}
    after
      remaining_ms(sample.observe_until) -> :missing
    end
  end

  defp start_sample_trace(owner) do
    trace = :trace.session_create(:admission_sample, self(), [])
    returns = [{:_, [], [{:return_trace}]}]
    :trace.function(trace, {Postgres, :put_checkpoint, 2}, returns, [:local])
    :trace.function(trace, {__MODULE__, :hold_admission_checkpoint, 5}, returns, [:local])
    :trace.function(trace, {:erlang, :exit, 2}, [{[:_, :kill], [], []}], [:local])
    :trace.process(trace, owner, true, [:set_on_spawn, :call, :procs, :monotonic_timestamp])
    trace
  end

  defp sample_trace_events(trace, cutoff) do
    delivered = :trace.delivered(trace, :all)
    collect_sample_trace(delivered, cutoff, [])
  end

  defp collect_sample_trace(delivered, cutoff, events) do
    receive do
      {:trace_delivered, :all, ^delivered} ->
        {:ok, Enum.reverse(events)}

      event when elem(event, 0) == :trace_ts ->
        collect_sample_trace(delivered, cutoff, [event | events])
    after
      remaining_ms(cutoff) -> {:timeout, Enum.reverse(events)}
    end
  end

  defp hold_admission_checkpoint(parent, key, stream, checkpoint, result) do
    [bootstrap | _] = Process.get(:"$ancestors")
    held_at = now_us()
    :ets.insert(checkpoint, {key, self(), bootstrap, held_at, nil})
    send(parent, {:admission_held, key, stream, self(), held_at})

    receive do
      {:admission_release, ^key, moment, action} ->
        hold(moment)
        :ets.update_element(checkpoint, key, {5, now_us()})

        if action == :park do
          receive do
            {:continue_checkpoint_reply, ^key} -> :ok
          end
        end

        result

      {:admission_abort, ^key} ->
        Process.exit(self(), :kill)
    end
  end

  defp sample_state(pid, cutoff) do
    :sys.get_state(pid, remaining_ms(cutoff))
  catch
    :exit, _ -> :unavailable
  end

  defp sample_deadline(session, cutoff) do
    case sample_state(session, cutoff) do
      %{prepared: %{deadline: deadline}} -> deadline
      :unavailable -> nil
    end
  end

  defp remaining_ms(cutoff), do: max(0, cutoff - now_ms())
  defp now_ms, do: System.monotonic_time(:millisecond)
  defp now_us, do: System.monotonic_time(:microsecond)

  # A timer is up to a millisecond late, so the last part of the wait spins.
  defp hold(moment) do
    left = moment - System.monotonic_time(:microsecond)

    cond do
      left > 5_000 ->
        receive do
        after
          div(left, 1_000) - 5 -> hold(moment)
        end

      left > 0 ->
        # Bias only the fixture's final <=5 ms spin window.
        previous_priority = Process.flag(:priority, :high)

        try do
          spin_until(moment)
        after
          Process.flag(:priority, previous_priority)
        end

      true ->
        :ok
    end
  end

  defp spin_until(moment) do
    if moment > System.monotonic_time(:microsecond), do: spin_until(moment), else: :ok
  end
end
