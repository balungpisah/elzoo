# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)

defmodule Elzoo.RunEnginePrefixReaderTest.StopBeforeOwner do
  use GenServer

  def init(owner), do: {:ok, owner}

  def handle_call({:command, %{kind: :complete}}, {engine, _}, owner) do
    Process.exit(engine, :kill)
    {:noreply, owner}
  end

  def handle_call(message, _from, owner), do: {:reply, GenServer.call(owner, message), owner}
end

defmodule Elzoo.RunEnginePrefixReaderTest do
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Ecto.Adapters.SQL
  alias Elzoo.{DurableLog, DurableUnit, DynamicUnits, RunEngine}
  alias Elzoo.DurableLog.Postgres
  alias Elzoo.RunApprovalRelease, as: Run
  alias Elzoo.RunEngine.{PrefixReaderStore, TestPattern, TestRepo}

  @moduletag timeout: 600_000
  @scope %{tenant: "tenant", principal: "principal", run_id: "run"}
  @limits %{max_records: 65_536, max_bytes: 536_870_912}
  # With an unchanged prefix the Unit row decodes in either live reader are zero.
  # The original action processing also decodes records; budget both that work
  # and prefix advancement over the measured committed journal.
  @constant 0
  @per_record 1

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  setup_all do
    db = database()
    {:ok, registry} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.TestRegistry)
    {:ok, units} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.UnitRegistry)
    for process <- [registry, units], do: Process.unlink(process)

    on_exit(fn ->
      for process <- [registry, units, db], Process.alive?(process), do: Supervisor.stop(process)
    end)

    :ok
  end

  test "live_read_decode_bound at 50 and 200 settled slots, with external suffix and startup replay" do
    samples =
      for count <- [50, 200] do
        {c, engine, _hook, build} = completed(count)

        {:ok, [], head, _identity} =
          DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

        IO.puts("ELZ-505 slots=#{count} rows=#{head.revision} engine_decodes=#{build.decodes}")
        assert build.decodes > 0
        assert build.decodes <= @per_record * head.revision + @constant

        answers = measured_answers(c, engine, head.revision)
        assert [@constant, @constant, @constant] = Enum.map(answers, & &1.decodes)
        assert live_result(engine) === cold_result(c)
        assert live_transcript(engine) === cold_transcript(c)

        if count == 200 do
          append_owner_view(c)
          {:ok, [], tip, _} = DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)
          added = tip.revision - head.revision
          assert added > 0
          {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
          assert reply === cold_transcript(c)
          counts = reader_counts(events, engine, c.prefix)
          assert counts.ordinary == []
          assert counts.decodes == added
          assert counts.decodes <= added + @constant
          assert Enum.min(counts.attested) == head.revision + 1

          GenServer.stop(engine)
          stop_settled_unit!(c.directory, c.prefix)
          {reopened, events} = observe_reader(:new, fn -> start(c, result_reader: reader(c)) end)
          replayed = reader_counts(events, reopened, c.prefix)
          assert 1 in replayed.attested
          assert replayed.decodes >= tip.revision
          assert replayed.decodes <= @per_record * tip.revision
          assert Enum.map(measured_answers(c, reopened, tip.revision), & &1.decodes) == [0, 0, 0]
        end

        Enum.map(answers, & &1.decodes)
      end

    assert [equal, equal] = samples
  end

  for mutation <- [:replace, :delete] do
    test "read_answers_unchanged after an earlier committed #{mutation}" do
      compare_mutation(unquote(mutation))
    end
  end

  test "carried record and byte limits and pruning preserve ordinary answers" do
    {c, engine, _, _} = completed(3)
    retained = all_rows(c)
    bytes = Enum.sum(Enum.map(retained, &:erlang.iolist_size(DurableLog.canonical_bytes(&1))))

    for limits <- [
          %{@limits | max_records: length(retained) - 1},
          %{@limits | max_bytes: bytes - 1}
        ] do
      assert {:error, :read_limit} = live_result(engine, limits)
      assert {:error, :read_limit} = cold_result(c, limits)
      assert {:error, :read_limit} = live_transcript(engine, limits)
      assert {:error, :read_limit} = cold_transcript(c, limits)
    end

    {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    assert {:committed, _} = DurableUnit.checkpoint(unit)

    assert {:committed, 1} =
             Postgres.retain(c.postgres_unit_store, c.prefix, 0, 1, :crypto.strong_rand_bytes(16))

    assert {:error, :history} = live_result(engine)
    assert {:error, :history} = cold_result(c)
    assert {:error, :history} = live_transcript(engine)
    assert {:error, :history} = cold_transcript(c)
  end

  test "stale_fold_refused when a committed replacement lands between observations at the same head" do
    {c, engine, hook, _} = completed(3)
    {:ok, before} = live_transcript(engine)
    test = self()

    Agent.update(hook, fn _ ->
      fn operation, stream, _from, reply ->
        if operation == :read_with_prefix_identity and stream == c.prefix do
          Agent.update(hook, fn _ -> nil end)
          send(test, {:prefix_observed, self()})

          receive do
            :release_prefix -> :ok
          after
            5_000 -> raise "prefix barrier not released"
          end
        end

        reply
      end
    end)

    read = Task.async(fn -> live_transcript(engine) end)
    assert_receive {:prefix_observed, ^engine}, 5_000
    mutate(c, :replace)
    expected = cold_transcript(c)
    assert expected != {:ok, before}
    send(engine, :release_prefix)
    assert Task.await(read) === expected
    assert live_result(engine) === cold_result(c)
  end

  test "a page changes identity during suffix advancement, or attestation fails on a warm prefix" do
    {c, engine, hook, _} = completed(3)
    assert live_transcript(engine) === cold_transcript(c)
    {:ok, [], before, _} = DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)
    append_owner_view(c)
    {:ok, [], tip, _} = DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)
    first_suffix = before.revision + 1
    second_page = tip.revision + 1

    Agent.update(hook, fn _ ->
      fn
        :read_with_prefix_identity,
        stream,
        ^second_page,
        {:ok, rows, head, <<installation::128, global::64, stream_gen::64>>}
        when stream == c.prefix ->
          {:ok, rows, head, <<installation::128, global::64, stream_gen + 1::64>>}

        _, _, _, reply ->
          reply
      end
    end)

    {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
    assert reply === cold_transcript(c)
    counts = reader_counts(events, engine, c.prefix)
    assert first_suffix in counts.attested
    assert second_page in counts.attested
    assert 1 in counts.ordinary

    Agent.update(hook, fn _ -> nil end)
    assert live_transcript(engine) === cold_transcript(c)

    Agent.update(hook, fn _ ->
      fn
        :read_with_prefix_identity, stream, _, _reply when stream == c.prefix ->
          {:error, :unavailable}

        _, _, _, reply ->
          reply
      end
    end)

    {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
    assert reply === cold_transcript(c)
    assert 1 in reader_counts(events, engine, c.prefix).ordinary
  end

  test "an unmigrated store retains ordinary full replay and the ordinary head recheck" do
    {c, engine, hook, _} = completed(3, false)
    {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
    assert reply === cold_transcript(c)
    assert 1 in reader_counts(events, engine, c.prefix).ordinary

    {:ok, [], head} = DurableLog.read(c.store, c.prefix, 65_537, 1)
    tail = head.revision + 1
    count = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

    Agent.update(hook, fn _ ->
      fn operation, stream, from, reply ->
        if operation == :read and stream == c.prefix and from == tail and
             Agent.get_and_update(count, &{&1, &1 + 1}) == 1,
           do: {:error, :unavailable},
           else: reply
      end
    end)

    assert {:error, :unavailable} = live_transcript(engine)
    Agent.update(count, fn _ -> 0 end)
    assert {:error, :unavailable} = cold_transcript(c)
  end

  test "an attested active Run advances to its newly committed Attempt" do
    c = fixture(attested: true)
    engine = start(c, result_reader: reader(c))
    assert live_transcript(engine) === cold_transcript(c)

    assert {:ok, :applied} =
             RunEngine.control(
               engine,
               "next",
               %{kind: :begin_attempt, attempt_id: "second"},
               verified()
             )

    assert view(engine).attempt_id == "second"
    assert live_transcript(engine) === cold_transcript(c)
  end

  test "a pending stop is delivered before startup attestation reads" do
    hook = start_supervised!({Agent, fn -> nil end}, id: make_ref())

    c =
      fixture(
        attested: true,
        unit_store_transform: &PrefixReaderStore.new(&1, hook),
        pattern: {TestPattern, :step, %{requests: [request([finish_action("failure")])]}}
      )

    owner =
      start_supervised!(%{
        id: make_ref(),
        start: {GenServer, :start_link, [__MODULE__.StopBeforeOwner, c.run]}
      })

    engine = start(c, run_owner: owner, result_reader: reader(c))
    monitor = Process.monitor(engine)
    catch_exit(send_input(engine))
    assert_receive {:DOWN, ^monitor, :process, ^engine, :killed}, 5_000
    assert {:ok, %{outcome: nil}} = Run.status(c.run, "run")
    assert {:ok, unit} = DynamicUnits.find(c.directory, c.prefix)
    assert %{control: %{stop_pending: :failed}} = DurableUnit.snapshot(unit)
    observed = start_supervised!({Agent, fn -> [] end}, id: make_ref())

    Agent.update(hook, fn _ ->
      fn operation, stream, from, reply ->
        if operation == :read_with_prefix_identity and stream == c.prefix do
          {:ok, view} = Run.status(c.run, "run")
          Agent.update(observed, &[{from, view.outcome} | &1])
        end

        reply
      end
    end)

    restarted = start(c, result_reader: reader(c))
    assert %{outcome: :failed, stop_pending: nil} = view(restarted)
    observations = Agent.get(observed, &Enum.reverse/1)
    assert [{1, :failed} | _] = observations
    assert Enum.all?(observations, fn {_, outcome} -> outcome == :failed end)
    assert {:failed, %{action_id: "failure"}} = live_result(restarted)
  end

  test "a same-identity empty-tail recheck with a different head discards the staged fold" do
    {c, engine, hook, _} = completed(3)
    {:ok, [], head, identity} = DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)
    tail = head.revision + 1
    count = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

    Agent.update(hook, fn _ ->
      fn operation, stream, from, reply ->
        if operation == :read_with_prefix_identity and stream == c.prefix and from == tail and
             Agent.get_and_update(count, &{&1, &1 + 1}) == 1 do
          {:ok, [], page_head, ^identity} = reply
          Agent.update(hook, fn _ -> nil end)
          {:ok, [], %{page_head | revision: page_head.revision + 1}, identity}
        else
          reply
        end
      end
    end)

    {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
    assert reply === cold_transcript(c)
    counts = reader_counts(events, engine, c.prefix)
    assert Enum.count(counts.attested, &(&1 == tail)) >= 2
    assert 1 in counts.ordinary
    assert_fresh_attested_replay(c, engine, head.revision)
  end

  test "a real append after the initial observation invalidates the staged head without changing identity" do
    {c, engine, hook, _} = completed(3)

    assert {:ok, [], before, identity} =
             DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

    test = self()

    Agent.update(hook, fn _ ->
      fn operation, stream, _from, reply ->
        if operation == :read_with_prefix_identity and stream == c.prefix do
          Agent.update(hook, fn _ -> nil end)
          send(test, {:head_observed, self()})

          receive do
            :release_head -> :ok
          after
            10_000 -> raise "head barrier not released"
          end
        end

        reply
      end
    end)

    {read, events} =
      observe_reader(engine, fn ->
        read = Task.async(fn -> live_transcript(engine) end)
        assert_receive {:head_observed, ^engine}, 5_000
        append_owner_view(c)

        assert {:ok, [], head, ^identity} =
                 DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

        assert head.revision > before.revision
        expected = cold_transcript(c)
        send(engine, :release_head)
        reply = Task.await(read, 10_000)
        assert reply === expected
        head.revision
      end)

    assert 1 in reader_counts(events, engine, c.prefix).ordinary
    assert_fresh_attested_replay(c, engine, read)
  end

  test "a malformed attestation discards a warm prefix and uses ordinary revision one" do
    {c, engine, hook, _} = completed(3)
    {:ok, [], head, _} = DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

    Agent.update(hook, fn _ ->
      fn
        :read_with_prefix_identity, stream, _, {:ok, rows, head, _} when stream == c.prefix ->
          Agent.update(hook, fn _ -> nil end)
          {:ok, rows, head, :malformed}

        _, _, _, reply ->
          reply
      end
    end)

    {reply, events} = observe_reader(engine, fn -> live_result(engine) end)
    assert reply === cold_result(c)
    assert 1 in reader_counts(events, engine, c.prefix).ordinary
    assert_fresh_attested_replay(c, engine, head.revision)
  end

  test "a warm attested root failure reads its actual evidence with no Unit replay" do
    finish = finish_action("failure", %{"reason" => "stopped"})
    c = fixture(attested: true, pattern: {TestPattern, :step, %{requests: [request([finish])]}})
    engine = start(c, result_reader: reader(c))
    assert {:ok, :applied} = send_input(engine)
    assert %{outcome: :failed} = wait_for(engine, &(&1.outcome == :failed))
    assert {:ok, %{evidence_ref: ref}} = Run.status(c.run, "run")

    expected =
      {:failed,
       %{
         run_id: "run",
         attempt_id: "attempt",
         operation_id: "operation",
         action_id: "failure",
         schema_id: "result",
         schema_version: 1,
         payload: finish["payload"],
         evidence_ref: ref
       }}

    assert_failed_result_prefix(c, engine, expected)
  end

  test "a warm attested plain owner failure reads terminal failed with no Unit replay" do
    c = fixture(attested: true)
    engine = start(c, result_reader: reader(c))
    assert {:ok, owner} = Run.status(c.run, "run")

    assert {:ok, _, _} =
             Run.command(c.run, %{
               kind: :complete,
               run_id: "run",
               attempt_id: "attempt",
               outcome: :failed,
               reason: "engine",
               evidence_ref: nil,
               expected_revision: owner.revision
             })

    assert {:ok, :applied} = RunEngine.input(engine, "after-end", wake(), verified())
    assert %{outcome: :failed, stop_pending: nil} = view(engine)
    assert_failed_result_prefix(c, engine, {:terminal, :failed})
  end

  for budget <- [:records, :bytes] do
    test "an attested #{budget} budget exhaustion does not replay the journal on later commits" do
      {c, engine, _hook, marker} = exhausted_run(unquote(budget))

      for id <- ["later-one", "later-two"] do
        {reply, events} =
          observe_reader(engine, fn -> RunEngine.input(engine, id, wake(), verified()) end)

        assert reply == {:ok, :applied}
        counts = reader_counts(events, engine, c.prefix)
        assert counts.attested != []
        refute 1 in counts.attested
        assert counts.decodes == 0
        assert %{verified_prefix: nil, prefix_exhausted: current} = :sys.get_state(engine)
        assert current.identity == marker.identity
        assert current.head.revision > marker.head.revision
        assert current.charged == marker.charged
      end

      # The marker cannot answer a reader. The smaller private construction
      # budget is exhausted, but the ordinary public budget still permits this
      # history, and both answers must agree exactly.
      {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
      assert {:ok, _} = reply
      assert reply === cold_transcript(c)
      assert 1 in reader_counts(events, engine, c.prefix).ordinary
    end
  end

  test "an exhaustion marker is discarded on a committed identity change and rebuilt only by replay" do
    {c, engine, _hook, marker} = exhausted_run(:records)
    table = Postgres.identifier(c.prefix) <> ".elzoo_log_records"

    assert %{num_rows: 1} =
             SQL.query!(
               TestRepo,
               "UPDATE #{table} SET payload = payload WHERE stream = $1 AND sequence = 1",
               [c.prefix]
             )

    assert {:ok, [], head, changed} =
             DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

    assert head == marker.head
    refute changed == marker.identity

    {reply, events} =
      observe_reader(engine, fn -> RunEngine.input(engine, "identity-lost", wake(), verified()) end)

    assert reply == {:ok, :applied}
    assert reader_counts(events, engine, c.prefix).attested != []
    assert %{verified_prefix: nil, prefix_exhausted: nil} = :sys.get_state(engine)

    {reply, events} =
      observe_reader(engine, fn -> RunEngine.input(engine, "rebuild", wake(), verified()) end)

    assert reply == {:ok, :applied}
    assert 1 in reader_counts(events, engine, c.prefix).attested
    assert %{verified_prefix: nil, prefix_exhausted: %{identity: ^changed}} = :sys.get_state(engine)
    assert live_transcript(engine) === cold_transcript(c)
  end

  test "failed continuity observations and a forged budget charge cannot preserve an exhaustion marker" do
    {c, engine, hook, _marker} = exhausted_run(:bytes)

    for {fault, id} <- [{:malformed, "bad-token"}, {:head, "bad-head"}] do
      count = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      Agent.update(hook, fn _ ->
        fn operation, stream, _, reply ->
          if operation == :read_with_prefix_identity and stream == c.prefix and
               Agent.get_and_update(count, &{&1, &1 + 1}) == if(fault == :head, do: 1, else: 0) do
            {:ok, rows, head, token} = reply
            Agent.update(hook, fn _ -> nil end)

            case fault do
              :malformed -> {:ok, rows, head, :malformed}
              :head -> {:ok, rows, %{head | revision: head.revision + 1}, token}
            end
          else
            reply
          end
        end
      end)

      assert {:ok, :applied} = RunEngine.input(engine, id, wake(), verified())
      assert %{verified_prefix: nil, prefix_exhausted: nil} = :sys.get_state(engine)

      {reply, events} =
        observe_reader(engine, fn ->
          RunEngine.input(engine, id <> "-rebuild", wake(), verified())
        end)

      assert reply == {:ok, :applied}
      assert 1 in reader_counts(events, engine, c.prefix).attested
      assert %{prefix_exhausted: marker} = :sys.get_state(engine)
      assert is_map(marker)
    end

    # Even with the genuine Store identity and head, a marker whose asserted
    # charge does not exceed the budget is invalid. It must not replace replay.
    :sys.replace_state(engine, fn state ->
      %{state | prefix_exhausted: %{state.prefix_exhausted | charged: %{records: 1, bytes: 1}}}
    end)

    {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
    assert reply === cold_transcript(c)
    assert 1 in reader_counts(events, engine, c.prefix).ordinary
    assert %{verified_prefix: nil, prefix_exhausted: nil} = :sys.get_state(engine)
  end

  test "an exhaustion marker never supplies a result or its public limit answer" do
    {c, engine, _, _} = completed(3)

    :sys.replace_state(engine, fn state ->
      %{state | prefix_limits: %{@limits | max_records: 1}, verified_prefix: nil}
    end)

    assert {:ok, _} = cold_result(c)
    assert {:error, :read_limit} = cold_result(c, %{@limits | max_records: 1})

    for limits <- [@limits, %{@limits | max_records: 1}] do
      expected = cold_result(c, limits)
      {reply, events} = observe_reader(engine, fn -> live_result(engine, limits) end)
      assert reply === expected
      assert 1 in reader_counts(events, engine, c.prefix).ordinary
      assert %{verified_prefix: nil, prefix_exhausted: marker} = :sys.get_state(engine)
      assert is_map(marker)
    end
  end

  test "an impossible over-budget charge on a real unexhausted journal cannot suppress fresh construction" do
    c = fixture(attested: true)
    engine = start(c, result_reader: reader(c))

    assert {:ok, [], head, identity} =
             DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

    rows = all_rows(c)
    assert length(rows) == head.revision and head.revision < @limits.max_records

    assert Enum.sum(Enum.map(rows, &:erlang.iolist_size(DurableLog.canonical_bytes(&1)))) <
             @limits.max_bytes

    # Every binding is genuine, but one Unit row cannot hold more than the
    # entire public byte budget. This is not a possible one-row crossing.
    forged = %{
      store: c.store,
      stream: c.prefix,
      run_id: "run",
      head: head,
      identity: identity,
      limits: @limits,
      charged: %{records: 1, bytes: @limits.max_bytes + 1}
    }

    :sys.replace_state(engine, &%{&1 | verified_prefix: nil, prefix_exhausted: forged})
    assert {:ok, :applied} = RunEngine.input(engine, "discard-forged", wake(), verified())
    assert %{verified_prefix: nil, prefix_exhausted: nil} = :sys.get_state(engine)

    {reply, events} =
      observe_reader(engine, fn -> RunEngine.input(engine, "fresh-build", wake(), verified()) end)

    assert reply == {:ok, :applied}
    counts = reader_counts(events, engine, c.prefix)
    assert 1 in counts.attested
    assert counts.decodes > 0
    assert %{verified_prefix: prefix, prefix_exhausted: nil} = :sys.get_state(engine)
    assert prefix.identity == identity
    assert live_transcript(engine) === cold_transcript(c)
  end

  defp exhausted_run(budget) do
    hook = start_supervised!({Agent, fn -> nil end}, id: make_ref())
    c = fixture(attested: true, unit_store_transform: &PrefixReaderStore.new(&1, hook))
    engine = start(c, result_reader: reader(c))

    assert {:ok, [], head, identity} =
             DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

    bytes = Enum.sum(Enum.map(all_rows(c), &:erlang.iolist_size(DurableLog.canonical_bytes(&1))))

    # Lower only the engine-private construction budget, not its public reader
    # limits or the real Store. Cross it using an actual committed Unit input.
    limits =
      case budget do
        :records -> %{@limits | max_records: head.revision + 1}
        :bytes -> %{@limits | max_bytes: bytes + 1}
      end

    :sys.replace_state(engine, &%{&1 | prefix_limits: limits})
    assert {:ok, :applied} = RunEngine.input(engine, "cross-budget", wake(), verified())
    assert %{verified_prefix: nil, prefix_exhausted: marker} = :sys.get_state(engine)
    assert %{identity: ^identity, limits: ^limits, charged: charged} = marker
    assert marker.head.revision > head.revision
    assert charged.records > limits.max_records or charged.bytes > limits.max_bytes
    {c, engine, hook, marker}
  end

  defp assert_failed_result_prefix(c, engine, expected) do
    assert {:ok, [], head, _} = DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)
    assert cold_result(c) === expected

    for _ <- 1..2 do
      {reply, events} = observe_reader(engine, fn -> live_result(engine) end)
      assert reply === expected
      counts = reader_counts(events, engine, c.prefix)
      assert counts.decodes == 0
      assert counts.ordinary == []
      assert counts.attested != []
      assert Enum.all?(counts.attested, &(&1 == head.revision + 1))
    end
  end

  defp assert_fresh_attested_replay(c, engine, revision) do
    {reply, events} = observe_reader(engine, fn -> live_transcript(engine) end)
    assert reply === cold_transcript(c)
    counts = reader_counts(events, engine, c.prefix)
    assert 1 in counts.attested
    assert counts.ordinary == []
    assert counts.decodes == revision
  end

  defp completed(count, attested \\ true) do
    hook = start_supervised!({Agent, fn -> nil end}, id: make_ref())

    script =
      1..(count - 1)
      |> Enum.chunk_every(63)
      |> Enum.flat_map(fn ids ->
        [request(Enum.map(ids, &action("work-#{&1}"))) | List.duplicate(:wait, length(ids) - 1)]
      end)
      |> Kernel.++([request([finish_action("finish", %{"action_id" => "work-1"})])])

    c =
      fixture(
        attested: attested,
        unit_store_transform: &PrefixReaderStore.new(&1, hook),
        pattern: {TestPattern, :waiting, %{name: "prefix", script: script}},
        request_cap: 256,
        budget: %{cap: 10_000, unit: "credits", id: "budget", incarnation: "sealed"}
      )

    {engine, events} =
      observe_reader(:new, fn ->
        engine = start(c, result_reader: reader(c))
        assert {:ok, :applied} = send_input(engine)
        now = System.monotonic_time(:millisecond)

        assert %{outcome: :completed, slots: slots} =
                 wait_for_finish_status(engine, &(&1.outcome == :completed), now, now + 240_000)

        assert map_size(slots) == count
        engine
      end)

    {c, engine, hook, reader_counts(events, engine, c.prefix)}
  end

  defp measured_answers(c, engine, revision) do
    for fun <- [
          fn -> live_result(engine) end,
          fn -> live_transcript(engine) end,
          fn -> live_result(engine) end
        ] do
      {reply, events} = observe_reader(engine, fun)
      assert {:ok, _} = reply
      counts = reader_counts(events, engine, c.prefix)
      assert counts.decodes <= @constant
      assert counts.ordinary == []
      assert counts.attested != []
      assert Enum.all?(counts.attested, &(&1 == revision + 1))
      counts
    end
  end

  defp compare_mutation(mutation) do
    {c, engine, _, _} = completed(3)
    assert {:ok, _} = before = live_transcript(engine)
    mutate(c, mutation)
    refute cold_transcript(c) === before

    for {live, cold} <- [
          {fn -> live_transcript(engine) end, fn -> cold_transcript(c) end},
          {fn -> live_result(engine) end, fn -> cold_result(c) end}
        ] do
      expected = cold.()
      {reply, events} = observe_reader(engine, live)
      assert reply === expected
      assert 1 in reader_counts(events, engine, c.prefix).ordinary
    end
  end

  defp mutate(c, operation) do
    {:ok, [], head, identity} = DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)
    table = Postgres.identifier(c.prefix) <> ".elzoo_log_records"

    case operation do
      :delete ->
        assert %{num_rows: 1} =
                 SQL.query!(TestRepo, "DELETE FROM #{table} WHERE stream = $1 AND sequence = 1", [
                   c.prefix
                 ])

      :replace ->
        [first, later | _] = Enum.filter(all_rows(c), &(&1.kind == "result"))
        replacement = %{first | payload: later.payload}
        digest = DurableLog.digest(replacement)

        assert :ok =
                 DurableLog.validate_row(
                   %{replacement | digest: digest},
                   DurableUnit.fold(c.unit_opts),
                   DurableUnit.limits(c.unit_opts)
                 )

        assert %{num_rows: 1} =
                 SQL.query!(
                   TestRepo,
                   "UPDATE #{table} SET payload = $1, digest = $2 WHERE stream = $3 AND sequence = $4",
                   [replacement.payload, digest, c.prefix, first.sequence]
                 )
    end

    assert {:ok, [], ^head, changed} =
             DurableLog.read_with_prefix_identity(c.store, c.prefix, 65_537, 1)

    refute changed == identity
  end

  defp append_owner_view(c) do
    record =
      Enum.find_value(Enum.reverse(all_rows(c)), fn row ->
        case :erlang.binary_to_term(row.payload, [:safe]) do
          {1, {_, %{kind: :run_view} = record}} when row.kind == "input" -> record
          _ -> nil
        end
      end)

    assert is_map(record)
    # Reading the settled journal can outlast the Unit's idle interval.
    assert {:ok, old_unit} = DynamicUnits.start(c.directory, c.prefix)
    assert :ok = DynamicUnits.stop(c.directory, c.prefix)
    assert {:ok, replacement_unit} = DynamicUnits.start(c.directory, c.prefix)
    refute replacement_unit == old_unit

    assert {:ok, :applied} =
             DurableUnit.step(replacement_unit, "outside-owner-view", record, 60_000)
  end

  defp all_rows(c), do: all_rows(c.store, c.prefix, 1, [])

  defp all_rows(store, stream, from, acc) do
    {:ok, rows, head} = DurableLog.read(store, stream, from, 1_000)
    next = from + length(rows)
    acc = Enum.reverse(rows, acc)
    if next > head.revision, do: Enum.reverse(acc), else: all_rows(store, stream, next, acc)
  end

  defp reader(c), do: %{evidence_store: c.evidence_store, retention_count: 1_024}

  defp cold_opts(c) do
    Keyword.take(c.opts, [:store, :identity, :run_id, :tenant, :principal, :bindings])
    |> Keyword.merge(
      run_store: c.run_store,
      run_stream: "runs",
      evidence: %{stream: "evidence"},
      result_reader: reader(c)
    )
  end

  defp cold_result(c, limits \\ @limits), do: RunEngine.read_result(cold_opts(c), @scope, limits)

  defp cold_transcript(c, limits \\ @limits),
    do: RunEngine.read_transcript(cold_opts(c), @scope, limits)

  defp live_result(engine, limits \\ @limits), do: RunEngine.result(engine, @scope, limits)
  defp live_transcript(engine, limits \\ @limits), do: RunEngine.transcript(engine, @scope, limits)
end
