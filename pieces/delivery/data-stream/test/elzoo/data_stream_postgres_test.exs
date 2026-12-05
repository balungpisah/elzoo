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
    {:ok, mode} = Agent.start_link(fn -> :normal end)
    parent = self()

    dispatch = fn op, req, run ->
      m = Agent.get(mode, & &1)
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
    Agent.update(c.mode, fn _ -> :lost_dispatch_checkpoint end)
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
    Agent.update(c.mode, fn _ -> :normal end)
    {:ok, h2} = Stream.start(owner, effect, sink)
    assert Fixture.terminal(h2).reason == :intent_unavailable
    refute_receive {:stream_request, _, _, _, _}, 20
    GenServer.stop(owner)
  end

  test "local complete survives indeterminate settlement with provider usage unaltered", c do
    Agent.update(c.mode, fn _ -> :lost_settlement end)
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
    Agent.update(c.mode, fn _ -> :lost_settlement end)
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
    Agent.update(c.mode, fn _ -> :block_dispatch_checkpoint end)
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
      deadline = sample_deadline(sample.entry.session, sample.cleanup_cutoff)
      stream_cutoff = min(cutoff, deadline || now_ms())
      target = if deadline, do: deadline * 1_000 + step

      case await_checkpoint(sample, remaining_ms(stream_cutoff)) do
        {:held, worker, _held_at} when is_integer(target) ->
          send(worker, {:admission_release, sample.key, target})

        _ ->
          :ok
      end

      terminal = Fixture.terminal(sample.handle, remaining_ms(sample.cleanup_cutoff))
      timing = checkpoint_timing(sample, deadline)
      refute Process.alive?(sample.entry.sup)

      if step >= 0 do
        peer = sample.peer.id
        refute_receive {:stream_request, ^peer, _, _, _}, 20
      end

      assert_sample_terminal(sample, terminal)
      {terminal.reason, timing}
    end)
  end

  defp checkpoint_timing(sample, deadline) do
    case :ets.lookup(sample.checkpoint, sample.key) do
      [{_key, phase, worker, held_at, released_at}] ->
        # The worker's own trace timestamps its exit. Its checkpoint state
        # persists across cleanup, so a killed waiter and a late release
        # produce different observations.
        exit_trace = checkpoint_exit(worker, sample.cleanup_cutoff)
        refute Process.alive?(worker)

        %{
          deadline: if(deadline, do: deadline * 1_000),
          held: held_at,
          release: released_at,
          stopped_while_held: if(phase == :held, do: exit_trace),
          worker_exit: exit_trace
        }

      [] ->
        :missing_checkpoint
    end
  end

  @tag :admission_sweep
  test "admission failure prioritizes an expired lifetime before the real deadline message", c do
    for {phase, expected} <- [running: :intent_unavailable, expired: :timeout] do
      settings = Keyword.put(c.settings, :total_timeout_ms, 8_000)

      with_admission_sample(settings, c.mode, "failure-#{phase}", now_ms() + 8_000, fn sample ->
        assert {:held, worker, _held_at} = await_checkpoint(sample, 5_000)
        session = sample.entry.session
        original = :sys.get_state(session)
        assert original.prepared.deadline > now_ms()
        assert original.phase != :stopping
        assert is_pid(original.bootstrap)

        if phase == :expired do
          :sys.replace_state(session, &put_in(&1.prepared.deadline, now_ms() - 1))
        end

        assert 1 == :erlang.trace(session, true, [:receive, {:tracer, self()}])
        send(worker, {:admission_abort, sample.key})

        terminal = Fixture.terminal(sample.handle, 5_000)
        assert now_ms() < original.prepared.deadline
        token = original.token
        bootstrap = original.bootstrap

        assert_receive {:trace, ^session, :receive, {:DOWN, _, :process, ^bootstrap, :killed}}
        refute_receive {:trace, ^session, :receive, {:deadline, ^token}}, 0
        assert_sample_terminal(sample, terminal)
        assert terminal.reason == expected
        peer = sample.peer.id
        refute_receive {:stream_request, ^peer, _, _, _}, 20
        refute Process.alive?(worker)
        refute Process.alive?(sample.entry.sup)
      end)
    end
  end

  defp assert_sample_terminal(sample, terminal) do
    # Fixture.terminal/2 receives only this handle. Its owner entry binds
    # that handle to the same logical identity as the checkpoint and peer.
    # Admission can time out before it populates the optional correlation.
    assert sample.entry.logical_ref == sample.key
    assert terminal.correlation == :absent or terminal.correlation.intent_key == sample.intent_key
  end

  defp with_admission_sample(settings, mode, name, cutoff, run) do
    key = name <> "-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    identity = [settings[:tenant], "workspace-test", "stream-test", "generate_stream", key]
    intent_key = Elzoo.EffectIntent.Model.key(identity)
    stream = Elzoo.EffectIntent.Model.stream(intent_key)
    checkpoint = :ets.new(:admission_checkpoint, [:public])
    Agent.update(mode, fn _ -> {:hold_admission, stream, key, checkpoint} end)
    peer = Peer.start(self(), fn mod, socket -> Peer.response(mod, socket, Fixture.complete()) end)
    owner_start = now_ms()
    cleanup_cutoff = min(cutoff, owner_start + settings[:total_timeout_ms]) + @cleanup_allowance_ms

    try do
      {:ok, owner} = Stream.__start_loopback__(settings, peer.origin)

      try do
        {:ok, handle} =
          Stream.start(owner, Fixture.effect(%{"idempotency_key" => key}), &Fixture.ack/1)

        entry = :sys.get_state(owner, remaining_ms(cleanup_cutoff)).entries[handle.ref]

        try do
          run.(%{
            key: key,
            intent_key: intent_key,
            stream: stream,
            handle: handle,
            entry: entry,
            peer: peer,
            checkpoint: checkpoint,
            cleanup_cutoff: cleanup_cutoff
          })
        after
          stop_sample_owner(owner, cleanup_cutoff)
          await_sample_shutdown(entry.session, cleanup_cutoff)
          await_sample_shutdown(entry.sup, cleanup_cutoff)

          for {^key, _, worker, _, _} <- :ets.lookup(checkpoint, key) do
            await_sample_shutdown(worker, cleanup_cutoff)
          end
        end
      after
        stop_sample_owner(owner, cleanup_cutoff)
      end
    after
      Peer.stop(peer, remaining_ms(cleanup_cutoff))
      Agent.update(mode, fn _ -> :normal end)
      :ets.delete(checkpoint)
    end
  end

  defp stop_sample_owner(owner, cutoff) do
    if Process.alive?(owner) do
      try do
        GenServer.stop(owner, :normal, remaining_ms(cutoff))
      catch
        :exit, _ ->
          Process.unlink(owner)
          Process.exit(owner, :kill)
          await_sample_shutdown(owner, cutoff)
      end
    end
  end

  defp await_sample_shutdown(pid, cutoff) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      remaining_ms(cutoff) ->
        Process.demonitor(ref, [:flush])
        flunk("admission sample cleanup exceeded its allowance")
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

  defp checkpoint_exit(nil, _cutoff), do: nil

  defp checkpoint_exit(worker, cutoff) do
    receive do
      {:trace_ts, ^worker, :exit, reason, timestamp} ->
        {reason, System.convert_time_unit(timestamp, :native, :microsecond)}
    after
      remaining_ms(cutoff) -> nil
    end
  end

  defp hold_admission_checkpoint(parent, key, stream, checkpoint, result) do
    1 = :erlang.trace(self(), true, [:procs, :monotonic_timestamp, {:tracer, parent}])
    held_at = System.monotonic_time(:microsecond)
    :ets.insert(checkpoint, {key, :held, self(), held_at, nil})
    send(parent, {:admission_held, key, stream, self(), held_at})

    receive do
      {:admission_release, ^key, moment} ->
        hold(moment)

        :ets.insert(
          checkpoint,
          {key, :released, self(), held_at, System.monotonic_time(:microsecond)}
        )

        result

      {:admission_abort, ^key} ->
        Process.exit(self(), :kill)
    end
  end

  defp sample_deadline(session, cutoff) do
    :sys.get_state(session, remaining_ms(cutoff)).prepared.deadline
  catch
    :exit, {:noproc, _} -> nil
    :exit, {:normal, _} -> nil
  end

  defp remaining_ms(cutoff), do: max(0, cutoff - now_ms())
  defp now_ms, do: System.monotonic_time(:millisecond)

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
