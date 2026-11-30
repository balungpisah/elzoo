# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/run_engine_test_helper.exs", __DIR__)

defmodule Elzoo.RunEngineColdReadsTest do
  use ExUnit.Case, async: false
  import Elzoo.RunEngine.TestHelper
  alias Elzoo.{DurableLog, DynamicUnits, Lease, RunEngine}
  alias Elzoo.DurableLog.Memory
  alias Elzoo.RunApprovalRelease, as: Run
  alias Elzoo.RunEngine.TestPattern

  defmodule ReadOnlyStore do
    @moduledoc false
    alias Elzoo.DurableLog.Store

    def capabilities({__MODULE__, %{inner: inner}}), do: Store.read(inner, :capabilities, [])

    def read({__MODULE__, %{inner: inner, on_read: on_read}}, stream, from, limit) do
      if is_function(on_read, 3), do: on_read.(stream, from, limit)
      Store.read(inner, :read, [stream, from, limit])
    end

    def append(_store, _stream, _expected, _records, _outbox),
      do: raise("cold read must not append")

    def retain(_store, _stream, _from, _through, _nonce),
      do: raise("cold read must not retain")
  end

  defmodule FailingStore do
    @moduledoc false
    def read(_state, _stream, _from, _limit), do: {:error, :unavailable}
  end

  defmodule TransformingStore do
    @moduledoc false
    alias Elzoo.DurableLog.Store

    def capabilities({__MODULE__, %{inner: inner}}), do: Store.read(inner, :capabilities, [])

    def read(
          {__MODULE__, %{inner: inner, counter: counter, transform: transform}},
          stream,
          from,
          limit
        ) do
      n = Agent.get_and_update(counter, fn c -> {c + 1, c + 1} end)
      transform.(n, inner, stream, from, limit)
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  setup_all do
    pid = database()
    {:ok, registry} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.TestRegistry)
    {:ok, units} = Registry.start_link(keys: :unique, name: Elzoo.RunEngine.UnitRegistry)
    for process <- [registry, units], do: Process.unlink(process)

    on_exit(fn ->
      for process <- [registry, units, pid], Process.alive?(process), do: Supervisor.stop(process)
    end)

    :ok
  end

  describe "disposable PostgreSQL 19 backend" do
    test "completed Run matches live result/3 and transcript/3 with no live engine, no lease claim, and no mutation" do
      {c, engine} = completed_pg_run()
      live_result = RunEngine.result(engine, scope(), limits())
      live_transcript = RunEngine.transcript(engine, scope(), limits())
      assert {:ok, %{run_id: "run", payload: %{"accepted" => true}}} = live_result
      assert {:ok, %{run_id: "run", entries: entries}} = live_transcript
      assert entries != []

      stop_all_processes(c, engine)

      before_run = all_rows(c.run_store, "runs")
      before_unit = all_rows(c.store, c.opts[:identity])
      before_evidence = all_rows(c.evidence_store, c.opts[:evidence].stream)

      opts = cold_opts(c, read_only: true)
      before_pids = Process.list()

      assert ^live_result = RunEngine.read_result(opts, scope(), limits())
      assert ^live_transcript = RunEngine.read_transcript(opts, scope(), limits())

      assert [] == Registry.lookup(Elzoo.RunEngine.TestRegistry, c.opts[:identity])
      assert [] == Registry.lookup(Elzoo.RunEngine.UnitRegistry, c.opts[:identity])
      assert length(Process.list()) <= length(before_pids)

      assert ^before_run = all_rows(c.run_store, "runs")
      assert ^before_unit = all_rows(c.store, c.opts[:identity])
      assert ^before_evidence = all_rows(c.evidence_store, c.opts[:evidence].stream)
    end

    test "pending, cancelled, root-failed, and plain-failed Runs match live result/3 and transcript/3" do
      # Pending
      c_pending =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 %{
                   "type" => "request",
                   "version" => 1,
                   "actions" => [
                     %{
                       "id" => "ask-1",
                       "kind" => "ask_person",
                       "schema_id" => "ask",
                       "schema_version" => 1,
                       "payload" => %{"value" => 1}
                     }
                   ]
                 }
               ]
             }}
        )

      {:ok, eng_pending} = start_engine_with_reader(c_pending)
      assert {:ok, _} = RunEngine.input(eng_pending, "start", start_input(), verified())
      live_res = RunEngine.result(eng_pending, scope(), limits())
      live_tr = RunEngine.transcript(eng_pending, scope(), limits())
      assert {:pending, :not_completed} = live_res
      stop_all_processes(c_pending, eng_pending)

      assert ^live_res = RunEngine.read_result(cold_opts(c_pending), scope(), limits())
      assert ^live_tr = RunEngine.read_transcript(cold_opts(c_pending), scope(), limits())

      # Cancelled
      c_cancel = fixture()
      {:ok, eng_cancel} = start_engine_with_reader(c_cancel)
      assert {:ok, _} = RunEngine.input(eng_cancel, "start", start_input(), verified())

      assert {:ok, _} =
               RunEngine.input(
                 eng_cancel,
                 "cancel-1",
                 %{
                   "type" => "input",
                   "version" => 1,
                   "kind" => "cancel",
                   "attempt_id" => "attempt"
                 },
                 verified()
               )

      live_res = RunEngine.result(eng_cancel, scope(), limits())
      live_tr = RunEngine.transcript(eng_cancel, scope(), limits())
      assert {:terminal, :cancelled} = live_res
      stop_all_processes(c_cancel, eng_cancel)

      assert ^live_res = RunEngine.read_result(cold_opts(c_cancel), scope(), limits())
      assert ^live_tr = RunEngine.read_transcript(cold_opts(c_cancel), scope(), limits())

      # Root-failed (finish with no action_id)
      c_failed =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 %{
                   "type" => "request",
                   "version" => 1,
                   "actions" => [
                     %{
                       "id" => "fail-finish",
                       "kind" => "finish",
                       "schema_id" => "result",
                       "schema_version" => 1,
                       "payload" => %{"error" => "boom"}
                     }
                   ]
                 }
               ]
             }}
        )

      {:ok, eng_failed} = start_engine_with_reader(c_failed)
      assert {:ok, _} = RunEngine.input(eng_failed, "start", start_input(), verified())
      live_res = RunEngine.result(eng_failed, scope(), limits())
      live_tr = RunEngine.transcript(eng_failed, scope(), limits())
      assert {:failed, %{action_id: "fail-finish", payload: %{"error" => "boom"}}} = live_res
      stop_all_processes(c_failed, eng_failed)

      assert ^live_res = RunEngine.read_result(cold_opts(c_failed), scope(), limits())
      assert ^live_tr = RunEngine.read_transcript(cold_opts(c_failed), scope(), limits())

      # Plain-failed (owner marked :failed directly without root finish failure)
      c_plain = fixture()
      {:ok, eng_plain} = start_engine_with_reader(c_plain)
      assert {:ok, _} = RunEngine.input(eng_plain, "start", start_input(), verified())

      {:ok, plain_owner} = Run.status(c_plain.run, "run")

      assert {:ok, _, _} =
               Run.command(c_plain.run, %{
                 kind: :complete,
                 run_id: "run",
                 attempt_id: "attempt",
                 outcome: :failed,
                 reason: "host",
                 evidence_ref: nil,
                 expected_revision: plain_owner.revision
               })

      live_res = RunEngine.result(eng_plain, scope(), limits())
      live_tr = RunEngine.transcript(eng_plain, scope(), limits())
      assert {:terminal, :failed} = live_res
      stop_all_processes(c_plain, eng_plain)

      assert ^live_res = RunEngine.read_result(cold_opts(c_plain), scope(), limits())
      assert ^live_tr = RunEngine.read_transcript(cold_opts(c_plain), scope(), limits())
    end

    test "absent Run stream and absent Run record return {:error, :not_found}" do
      {c, engine} = completed_pg_run()
      stop_all_processes(c, engine)

      # Absent Run stream (never written)
      absent_stream_opts = Keyword.put(cold_opts(c), :run_stream, "runs/never-existed")
      assert {:error, :not_found} = RunEngine.read_result(absent_stream_opts, scope(), limits())

      assert {:error, :not_found} =
               RunEngine.read_transcript(absent_stream_opts, scope(), limits())

      # Absent Run record in an existing Run stream
      other_scope = %{scope() | run_id: "other-run"}
      absent_run_opts = Keyword.put(cold_opts(c), :run_id, "other-run")

      assert {:error, :not_found} =
               RunEngine.read_result(absent_run_opts, other_scope, limits())

      assert {:error, :not_found} =
               RunEngine.read_transcript(absent_run_opts, other_scope, limits())
    end

    test "enforces exact scope, limits, reader_unconfigured, invalid_options, read_limit, and retention" do
      {c, engine} = completed_pg_run()
      live_res = RunEngine.result(engine, scope(), limits())
      live_tr = RunEngine.transcript(engine, scope(), limits())
      stop_all_processes(c, engine)
      opts = cold_opts(c)

      # Invalid options
      for bad_opts <- [
            :not_a_keyword,
            Keyword.delete(opts, :store),
            Keyword.delete(opts, :identity),
            Keyword.delete(opts, :run_store),
            Keyword.delete(opts, :run_stream),
            Keyword.delete(opts, :run_id),
            Keyword.delete(opts, :tenant),
            Keyword.delete(opts, :principal),
            Keyword.delete(opts, :bindings),
            Keyword.put(opts, :store, :bad),
            Keyword.put(opts, :run_store, :bad),
            Keyword.put(opts, :protocol_version, 3),
            Keyword.put(opts, :protocol_version, 2),
            Keyword.put(opts, :result_reader, %{retention_count: 0}),
            Keyword.put(opts, :evidence, %{stream: 123}),
            Keyword.put(opts, :evidence, %{stream: "ev", extra: true}),
            Keyword.put(opts, :unknown_key, true),
            opts ++ [run_id: "run"]
          ] do
        assert {:error, :invalid_options} = RunEngine.read_result(bad_opts, scope(), limits())
        assert {:error, :invalid_options} = RunEngine.read_transcript(bad_opts, scope(), limits())
      end

      # Scope validation
      for bad_scope <- [
            nil,
            %{},
            %{scope() | tenant: "other"},
            %{scope() | principal: "other"},
            %{scope() | run_id: "other"},
            Map.put(scope(), :extra, true)
          ] do
        assert {:error, :scope} = RunEngine.read_result(opts, bad_scope, limits())
        assert {:error, :scope} = RunEngine.read_transcript(opts, bad_scope, limits())
      end

      # Limits validation
      for bad_limits <- [
            nil,
            %{max_records: 1},
            %{max_records: 0, max_bytes: 1},
            %{max_records: 65_537, max_bytes: 1},
            %{max_records: 1, max_bytes: 0},
            %{max_records: 1, max_bytes: 536_870_913},
            %{max_records: 1, max_bytes: 1, extra: true}
          ] do
        assert {:error, :invalid_limits} = RunEngine.read_result(opts, scope(), bad_limits)
        assert {:error, :invalid_limits} = RunEngine.read_transcript(opts, scope(), bad_limits)
      end

      # reader_unconfigured (checked after scope and limits)
      unconfigured = Keyword.delete(opts, :result_reader)
      assert {:error, :scope} = RunEngine.read_result(unconfigured, %{}, limits())
      assert {:error, :invalid_limits} = RunEngine.read_result(unconfigured, scope(), %{})
      assert {:error, :reader_unconfigured} = RunEngine.read_result(unconfigured, scope(), limits())

      assert {:error, :reader_unconfigured} =
               RunEngine.read_transcript(unconfigured, scope(), limits())

      # Exact read_limit parity
      unit_rows = all_rows(c.store, c.opts[:identity])
      unit_bytes = canonical_size(unit_rows)
      exact_tr = %{max_records: length(unit_rows), max_bytes: unit_bytes}

      assert ^live_tr = RunEngine.read_transcript(opts, scope(), exact_tr)

      assert {:error, :read_limit} =
               RunEngine.read_transcript(opts, scope(), %{
                 exact_tr
                 | max_records: exact_tr.max_records - 1
               })

      assert {:error, :read_limit} =
               RunEngine.read_transcript(opts, scope(), %{
                 exact_tr
                 | max_bytes: exact_tr.max_bytes - 1
               })

      {:ok, %{evidence_ref: %{sequence: ev_seq}}} = live_res
      {:ok, [ev_row], _} = DurableLog.read(c.evidence_store, c.opts[:evidence].stream, ev_seq, 1)
      ev_bytes = :erlang.iolist_size(DurableLog.canonical_bytes(ev_row))
      exact_res = %{max_records: length(unit_rows) + 1, max_bytes: unit_bytes + ev_bytes}

      assert ^live_res = RunEngine.read_result(opts, scope(), exact_res)

      assert {:error, :read_limit} =
               RunEngine.read_result(opts, scope(), %{
                 exact_res
                 | max_records: exact_res.max_records - 1
               })

      assert {:error, :read_limit} =
               RunEngine.read_result(opts, scope(), %{
                 exact_res
                 | max_bytes: exact_res.max_bytes - 1
               })

      # Unavailable store
      unavailable_opts = Keyword.put(opts, :run_store, {FailingStore, :down})
      assert {:error, :unavailable} = RunEngine.read_result(unavailable_opts, scope(), limits())

      assert {:error, :unavailable} =
               RunEngine.read_transcript(unavailable_opts, scope(), limits())

      # Pruned Run stream (low_water != 0), mid-read-shifting Run stream, and damaged Run stream -> :unavailable
      low_water_counter = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      low_water_run_store =
        {TransformingStore,
         %{
           inner: c.run_store,
           counter: low_water_counter,
           transform: fn _n, inner, stream, from, limit ->
             {:ok, rows, head} = Elzoo.DurableLog.Store.read(inner, :read, [stream, from, limit])
             {:ok, rows, %{head | low_water: 1}}
           end
         }}

      assert {:error, :unavailable} =
               RunEngine.read_result(
                 Keyword.put(opts, :run_store, low_water_run_store),
                 scope(),
                 limits()
               )

      assert {:error, :unavailable} =
               RunEngine.read_transcript(
                 Keyword.put(opts, :run_store, low_water_run_store),
                 scope(),
                 limits()
               )

      # Mid-read-shifting Run stream (head revision advances on head recheck) -> :unavailable
      for fun <- [&RunEngine.read_result/3, &RunEngine.read_transcript/3] do
        shift_counter = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

        shifting_run_store =
          {TransformingStore,
           %{
             inner: c.run_store,
             counter: shift_counter,
             transform: fn n, inner, stream, from, limit ->
               {:ok, rows, head} =
                 Elzoo.DurableLog.Store.read(inner, :read, [stream, from, limit])

               if n == 2,
                 do: {:ok, rows, %{head | revision: head.revision + 1}},
                 else: {:ok, rows, head}
             end
           }}

        assert {:error, :unavailable} =
                 fun.(Keyword.put(opts, :run_store, shifting_run_store), scope(), limits())
      end

      # Damaged Run stream (corrupted digest on row 1) -> :unavailable
      damaged_counter = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      damaged_run_store =
        {TransformingStore,
         %{
           inner: c.run_store,
           counter: damaged_counter,
           transform: fn _n, inner, stream, from, limit ->
             {:ok, rows, head} = Elzoo.DurableLog.Store.read(inner, :read, [stream, from, limit])

             rows =
               case rows do
                 [first | rest] -> [%{first | digest: <<0::256>>} | rest]
                 [] -> []
               end

             {:ok, rows, head}
           end
         }}

      assert {:error, :unavailable} =
               RunEngine.read_result(
                 Keyword.put(opts, :run_store, damaged_run_store),
                 scope(),
                 limits()
               )

      assert {:error, :unavailable} =
               RunEngine.read_transcript(
                 Keyword.put(opts, :run_store, damaged_run_store),
                 scope(),
                 limits()
               )

      # Pruned unit history -> :history for BOTH read_result/3 (completed Run) and read_transcript/3
      pruned_mem_pid =
        start_supervised!(
          {Memory,
           fold:
             Elzoo.DurableUnit.fold(
               operator: {RunEngine, :step, %{version: 1, control: nil, slots: %{}, requests: %{}}},
               retention_count: 1_024
             ),
           limits:
             Elzoo.DurableUnit.limits(
               max_record_bytes: 16_777_216,
               max_checkpoint_bytes: 33_554_432
             )},
          id: make_ref()
        )

      pruned_mem = Memory.store(pruned_mem_pid)

      c_pruned =
        fixture(
          unit_store: pruned_mem,
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 %{
                   "type" => "request",
                   "version" => 1,
                   "actions" => [
                     %{
                       "id" => "tool-1",
                       "kind" => "tool_call",
                       "schema_id" => "action",
                       "schema_version" => 1,
                       "payload" => %{"value" => 7}
                     }
                   ]
                 },
                 %{
                   "type" => "request",
                   "version" => 1,
                   "actions" => [
                     %{
                       "id" => "finish-1",
                       "kind" => "finish",
                       "schema_id" => "result",
                       "schema_version" => 1,
                       "payload" => %{"action_id" => "tool-1"}
                     }
                   ]
                 }
               ]
             }}
        )

      {:ok, eng_pruned} = start_engine_with_reader(c_pruned)
      assert {:ok, _} = RunEngine.input(eng_pruned, "start", start_input(), verified())
      assert_receive {:effect_started, provider, _}
      send(provider, {:result, %{}})

      assert {:ok, _} =
               RunEngine.input(
                 eng_pruned,
                 "outcome",
                 result("tool-1"),
                 verified(%{action_id: "tool-1", occurrence: {1, 0}})
               )

      assert {:ok, %{phase: :terminal, outcome: :completed}} = RunEngine.status(eng_pruned)
      {:ok, unit} = DynamicUnits.find(c_pruned.directory, c_pruned.opts[:identity])
      assert {:committed, _} = Elzoo.DurableUnit.checkpoint(unit)
      pruned_rows = all_rows(c_pruned.store, c_pruned.opts[:identity])
      through = length(pruned_rows)
      stop_all_processes(c_pruned, eng_pruned)

      assert {:committed, ^through} =
               Memory.retain(
                 pruned_mem,
                 c_pruned.opts[:identity],
                 0,
                 through,
                 :crypto.strong_rand_bytes(16)
               )

      assert {:error, :history} = RunEngine.read_result(cold_opts(c_pruned), scope(), limits())
      assert {:error, :history} = RunEngine.read_transcript(cold_opts(c_pruned), scope(), limits())
    end

    test "owner_snapshot recheck catches mid-read owner change and tolerates sibling Run updates" do
      # Case 1: sibling Run appended to shared run_stream between first and second owner read -> succeeds
      {c, engine} = completed_pg_run()
      live_res = RunEngine.result(engine, scope(), limits())
      live_tr = RunEngine.transcript(engine, scope(), limits())
      GenServer.stop(engine)
      assert :ok = DynamicUnits.stop(c.directory, c.opts[:identity])

      # Wrap unit_store so that reading unit page 1 triggers a sibling Run creation on c.run
      triggered = start_supervised!({Agent, fn -> false end}, id: make_ref())

      sibling_store =
        {ReadOnlyStore,
         %{
           inner: c.store,
           on_read: fn _stream, from, _limit ->
             if from == 1 and not Agent.get_and_update(triggered, &{&1, true}) do
               {:ok, ow} = Run.status(c.run, "run")

               {:ok, _, _} =
                 Run.command(c.run, %{
                   kind: :create,
                   run_id: "sibling-run",
                   operation_id: "op-sibling",
                   provider_refs: %{},
                   expected_revision: ow.revision
                 })
             end
           end
         }}

      sibling_opts = Keyword.put(cold_opts(c), :store, sibling_store)
      assert ^live_res = RunEngine.read_result(sibling_opts, scope(), limits())

      Agent.update(triggered, fn _ -> false end)

      sibling_store_2 =
        {ReadOnlyStore,
         %{
           inner: c.store,
           on_read: fn _stream, from, _limit ->
             if from == 1 and not Agent.get_and_update(triggered, &{&1, true}) do
               {:ok, ow} = Run.status(c.run, "run")

               {:ok, _, _} =
                 Run.command(c.run, %{
                   kind: :create,
                   run_id: "sibling-run-2",
                   operation_id: "op-sibling-2",
                   provider_refs: %{},
                   expected_revision: ow.revision
                 })
             end
           end
         }}

      assert ^live_tr =
               RunEngine.read_transcript(
                 Keyword.put(cold_opts(c), :store, sibling_store_2),
                 scope(),
                 limits()
               )

      # Case 2: THIS Run's owner_snapshot changes mid-read -> transcript returns :unavailable, result returns :completion_mismatch
      c2 =
        fixture(
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 %{
                   "type" => "request",
                   "version" => 1,
                   "actions" => [
                     %{
                       "id" => "ask-1",
                       "kind" => "ask_person",
                       "schema_id" => "ask",
                       "schema_version" => 1,
                       "payload" => %{"value" => 1}
                     }
                   ]
                 }
               ]
             }}
        )

      {:ok, eng2} = start_engine_with_reader(c2)
      assert {:ok, _} = RunEngine.input(eng2, "start", start_input(), verified())
      GenServer.stop(eng2)
      assert :ok = DynamicUnits.stop(c2.directory, c2.opts[:identity])

      mutated = start_supervised!({Agent, fn -> false end}, id: make_ref())

      mutating_store =
        {ReadOnlyStore,
         %{
           inner: c2.store,
           on_read: fn _stream, from, _limit ->
             if from == 1 and not Agent.get_and_update(mutated, &{&1, true}) do
               {:ok, ow} = Run.status(c2.run, "run")

               {:ok, _, _} =
                 Run.command(c2.run, %{
                   kind: :begin_attempt,
                   run_id: "run",
                   attempt_id: "attempt-2",
                   expected_revision: ow.revision
                 })
             end
           end
         }}

      assert {:error, :unavailable} =
               RunEngine.read_transcript(
                 Keyword.put(cold_opts(c2), :store, mutating_store),
                 scope(),
                 limits()
               )

      # Case 3: read_result/3 owner_snapshot recheck -> {:error, :completion_mismatch}
      # for BOTH a completed Run and a root-failed Run when the second owner read sees a different owner_snapshot
      {c_comp, eng_comp} = completed_pg_run()
      stop_all_processes(c_comp, eng_comp)

      {c_rf, eng_rf} = root_failed_pg_run()
      stop_all_processes(c_rf, eng_rf)

      for {c_first, c_second} <- [{c_comp, c_rf}, {c_rf, c_comp}] do
        switch_counter = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

        switching_run_store =
          {TransformingStore,
           %{
             inner: c_first.run_store,
             counter: switch_counter,
             transform: fn n, _inner, stream, from, limit ->
               target = if n <= 2, do: c_first.run_store, else: c_second.run_store
               Elzoo.DurableLog.Store.read(target, :read, [stream, from, limit])
             end
           }}

        assert {:error, :completion_mismatch} =
                 RunEngine.read_result(
                   Keyword.put(cold_opts(c_first), :run_store, switching_run_store),
                   scope(),
                   limits()
                 )

        assert Agent.get(switch_counter, & &1) >= 4
      end
    end

    test "protocol v2 cold read matches live result/3 and transcript/3" do
      c =
        fixture(
          protocol_version: 2,
          pattern:
            {TestPattern, :step,
             %{
               requests: [
                 %{
                   "type" => "request",
                   "version" => 2,
                   "actions" => [
                     %{
                       "id" => "ask-v2",
                       "kind" => "ask_person",
                       "schema_id" => "ask",
                       "schema_version" => 1,
                       "payload" => %{"value" => 1}
                     }
                   ]
                 }
               ]
             }}
        )

      {:ok, engine} = start_engine_with_reader(c)

      assert {:ok, _} = RunEngine.input(engine, "start-v2", start_input_v2(), verified())
      live_res = RunEngine.result(engine, scope(), limits())
      live_tr = RunEngine.transcript(engine, scope(), limits())
      assert {:pending, :not_completed} = live_res
      stop_all_processes(c, engine)

      opts = cold_opts(c)
      assert ^live_res = RunEngine.read_result(opts, scope(), limits())
      assert ^live_tr = RunEngine.read_transcript(opts, scope(), limits())
    end
  end

  describe "Memory backend" do
    test "completed, pending, cancelled, failed, and absent Runs match live result/3 and transcript/3 with zero mutations" do
      # Copy a real completed Run's streams from PG19 into fresh DurableLog.Memory stores
      # so Memory exercises the exact same real RunApprovalRelease, DurableUnit, and Evidence records.
      {c, engine} = completed_pg_run()
      live_res = RunEngine.result(engine, scope(), limits())
      live_tr = RunEngine.transcript(engine, scope(), limits())
      stop_all_processes(c, engine)

      unit_fold = Elzoo.DurableUnit.fold(c.unit_opts)
      unit_limits = Elzoo.DurableUnit.limits(c.unit_opts)

      ev_fold = %{
        initial: :ok,
        kinds: %{"completion" => :state_bearing},
        versions: [1],
        reduce: fn state, _, _, _ -> state end
      }

      ev_limits = %{max_record_bytes: 131_072, max_batch_size: 4, max_checkpoint_bytes: 1_048_576}

      mem_unit = start_memory_store(c.store, c.opts[:identity], unit_fold, unit_limits)
      mem_run = start_memory_store(c.run_store, "runs", Run.fold(), Run.limits())
      mem_ev = start_memory_store(c.evidence_store, c.opts[:evidence].stream, ev_fold, ev_limits)

      mem_opts =
        cold_opts(c)
        |> Keyword.put(:store, {ReadOnlyStore, %{inner: mem_unit, on_read: nil}})
        |> Keyword.put(:run_store, {ReadOnlyStore, %{inner: mem_run, on_read: nil}})
        |> Keyword.put(:result_reader, %{
          evidence_store: {ReadOnlyStore, %{inner: mem_ev, on_read: nil}},
          retention_count: 1_024
        })

      assert ^live_res = RunEngine.read_result(mem_opts, scope(), limits())
      assert ^live_tr = RunEngine.read_transcript(mem_opts, scope(), limits())

      # Absent stream on Memory
      assert {:error, :not_found} =
               RunEngine.read_result(
                 Keyword.put(mem_opts, :run_stream, "runs/absent"),
                 scope(),
                 limits()
               )

      assert {:error, :not_found} =
               RunEngine.read_transcript(
                 Keyword.put(mem_opts, :run_stream, "runs/absent"),
                 scope(),
                 limits()
               )

      # Absent run_id on Memory
      assert {:error, :not_found} =
               RunEngine.read_result(
                 Keyword.put(mem_opts, :run_id, "missing"),
                 %{scope() | run_id: "missing"},
                 limits()
               )

      # Pending + Cancelled on pure Memory RunApprovalRelease store
      {:ok, empty_mem_pid} = Memory.start_link(fold: Run.fold(), limits: Run.limits())
      empty_mem = Memory.store(empty_mem_pid)
      {:ok, lease_clock} = Elzoo.Lease.Clock.manual(2_000)
      {:ok, lease} = Lease.new(store: empty_mem, clock: {:manual, lease_clock})
      {:held, held} = Lease.claim(lease, "mem-runs", "owner", 3_600_000)

      {:ok, run_pid} =
        Run.start_link(store: empty_mem, lease: lease, held: held, effect_intent: %{})

      assert {:ok, rev1, _} =
               Run.command(run_pid, %{
                 kind: :create,
                 run_id: "run",
                 operation_id: "operation",
                 provider_refs: %{},
                 expected_revision: held.live.revision
               })

      assert {:ok, rev2, _} =
               Run.command(run_pid, %{
                 kind: :begin_attempt,
                 run_id: "run",
                 attempt_id: "attempt",
                 expected_revision: rev1
               })

      pending_opts =
        mem_opts
        |> Keyword.put(:run_store, {ReadOnlyStore, %{inner: empty_mem, on_read: nil}})
        |> Keyword.put(:run_stream, "mem-runs")

      assert {:pending, :not_completed} = RunEngine.read_result(pending_opts, scope(), limits())

      assert {:ok, _, _} =
               Run.command(run_pid, %{
                 kind: :complete,
                 run_id: "run",
                 attempt_id: "attempt",
                 outcome: :cancelled,
                 reason: "host",
                 evidence_ref: nil,
                 expected_revision: rev2
               })

      GenServer.stop(run_pid)

      assert {:terminal, :cancelled} = RunEngine.read_result(pending_opts, scope(), limits())

      # Root-failed Run on Memory backend
      {c_rf, eng_rf} = root_failed_pg_run()
      live_rf_res = RunEngine.result(eng_rf, scope(), limits())
      live_rf_tr = RunEngine.transcript(eng_rf, scope(), limits())
      assert {:failed, %{action_id: "fail-finish", payload: %{"error" => "boom"}}} = live_rf_res
      stop_all_processes(c_rf, eng_rf)

      rf_unit_fold = Elzoo.DurableUnit.fold(c_rf.unit_opts)
      rf_unit_limits = Elzoo.DurableUnit.limits(c_rf.unit_opts)

      mem_rf_unit =
        start_memory_store(c_rf.store, c_rf.opts[:identity], rf_unit_fold, rf_unit_limits)

      mem_rf_run = start_memory_store(c_rf.run_store, "runs", Run.fold(), Run.limits())

      mem_rf_ev =
        start_memory_store(c_rf.evidence_store, c_rf.opts[:evidence].stream, ev_fold, ev_limits)

      mem_rf_opts =
        cold_opts(c_rf)
        |> Keyword.put(:store, {ReadOnlyStore, %{inner: mem_rf_unit, on_read: nil}})
        |> Keyword.put(:run_store, {ReadOnlyStore, %{inner: mem_rf_run, on_read: nil}})
        |> Keyword.put(:result_reader, %{
          evidence_store: {ReadOnlyStore, %{inner: mem_rf_ev, on_read: nil}},
          retention_count: 1_024
        })

      assert ^live_rf_res = RunEngine.read_result(mem_rf_opts, scope(), limits())
      assert ^live_rf_tr = RunEngine.read_transcript(mem_rf_opts, scope(), limits())

      # Plain-failed Run on Memory backend
      c_plain = fixture()
      {:ok, eng_plain} = start_engine_with_reader(c_plain)
      assert {:ok, _} = RunEngine.input(eng_plain, "start", start_input(), verified())
      {:ok, plain_owner} = Run.status(c_plain.run, "run")

      assert {:ok, _, _} =
               Run.command(c_plain.run, %{
                 kind: :complete,
                 run_id: "run",
                 attempt_id: "attempt",
                 outcome: :failed,
                 reason: "host",
                 evidence_ref: nil,
                 expected_revision: plain_owner.revision
               })

      live_plain_res = RunEngine.result(eng_plain, scope(), limits())
      assert {:terminal, :failed} = live_plain_res
      stop_all_processes(c_plain, eng_plain)

      mem_plain_unit =
        start_memory_store(
          c_plain.store,
          c_plain.opts[:identity],
          Elzoo.DurableUnit.fold(c_plain.unit_opts),
          Elzoo.DurableUnit.limits(c_plain.unit_opts)
        )

      mem_plain_run = start_memory_store(c_plain.run_store, "runs", Run.fold(), Run.limits())

      mem_plain_opts =
        cold_opts(c_plain)
        |> Keyword.put(:store, {ReadOnlyStore, %{inner: mem_plain_unit, on_read: nil}})
        |> Keyword.put(:run_store, {ReadOnlyStore, %{inner: mem_plain_run, on_read: nil}})

      assert {:terminal, :failed} = RunEngine.read_result(mem_plain_opts, scope(), limits())
    end
  end

  defp root_failed_pg_run do
    c =
      fixture(
        pattern:
          {TestPattern, :step,
           %{
             requests: [
               %{
                 "type" => "request",
                 "version" => 1,
                 "actions" => [
                   %{
                     "id" => "fail-finish",
                     "kind" => "finish",
                     "schema_id" => "result",
                     "schema_version" => 1,
                     "payload" => %{"error" => "boom"}
                   }
                 ]
               }
             ]
           }}
      )

    {:ok, engine} = start_engine_with_reader(c)
    assert {:ok, _} = RunEngine.input(engine, "start", start_input(), verified())
    {c, engine}
  end

  defp completed_pg_run do
    c =
      fixture(
        pattern:
          {TestPattern, :step,
           %{
             requests: [
               %{
                 "type" => "request",
                 "version" => 1,
                 "actions" => [
                   %{
                     "id" => "tool-1",
                     "kind" => "tool_call",
                     "schema_id" => "action",
                     "schema_version" => 1,
                     "payload" => %{"value" => 7}
                   }
                 ]
               },
               %{
                 "type" => "request",
                 "version" => 1,
                 "actions" => [
                   %{
                     "id" => "finish-1",
                     "kind" => "finish",
                     "schema_id" => "result",
                     "schema_version" => 1,
                     "payload" => %{"action_id" => "tool-1"}
                   }
                 ]
               }
             ]
           }}
      )

    {:ok, engine} = start_engine_with_reader(c)
    assert {:ok, _} = RunEngine.input(engine, "start", start_input(), verified())
    assert_receive {:effect_started, provider, _}
    send(provider, {:result, %{}})

    assert {:ok, _} =
             RunEngine.input(
               engine,
               "outcome",
               result("tool-1"),
               verified(%{action_id: "tool-1", occurrence: {1, 0}})
             )

    assert {:ok, %{phase: :terminal, outcome: :completed}} = RunEngine.status(engine)
    {c, engine}
  end

  defp start_engine_with_reader(c) do
    opts =
      Keyword.put(c.opts, :result_reader, %{
        evidence_store: c.evidence_store,
        retention_count: 1_024
      })

    RunEngine.start_link(opts)
  end

  defp stop_all_processes(c, engine) do
    if Process.alive?(engine), do: GenServer.stop(engine)
    _ = DynamicUnits.stop(c.directory, c.opts[:identity])
    if Process.alive?(c.run), do: GenServer.stop(c.run)
    if Process.alive?(c.evidence), do: GenServer.stop(c.evidence)
    :ok
  end

  defp cold_opts(c, opts \\ []) do
    wrap = fn store ->
      if opts[:read_only], do: {ReadOnlyStore, %{inner: store, on_read: nil}}, else: store
    end

    base = [
      store: wrap.(c.store),
      identity: c.opts[:identity],
      run_store: wrap.(c.run_store),
      run_stream: "runs",
      run_id: c.opts[:run_id],
      tenant: c.opts[:tenant],
      principal: c.opts[:principal],
      bindings: c.opts[:bindings],
      evidence: %{stream: c.opts[:evidence].stream},
      result_reader: %{evidence_store: wrap.(c.evidence_store), retention_count: 1_024}
    ]

    base =
      if c.opts[:protocol_version],
        do: Keyword.put(base, :protocol_version, c.opts[:protocol_version]),
        else: base

    if c.opts[:event_source],
      do: Keyword.put(base, :event_source, c.opts[:event_source]),
      else: base
  end

  defp start_memory_store(pg_store, stream, fold, store_limits) do
    rows = all_rows(pg_store, stream)
    {:ok, pid} = Memory.start_link(fold: fold, limits: store_limits)
    store = Memory.store(pid)

    Enum.reduce(rows, 0, fn row, expected ->
      {:committed, next} =
        Memory.append(store, stream, expected, [row], [])

      next
    end)

    store
  end

  defp all_rows(store, stream), do: read_all(store, stream, 1, [])

  defp read_all(store, stream, from, acc) do
    {:ok, rows, _head} = DurableLog.read(store, stream, from, 1_000)

    case rows do
      [] -> Enum.reverse(acc)
      _ -> read_all(store, stream, List.last(rows).sequence + 1, Enum.reverse(rows, acc))
    end
  end

  defp canonical_size(rows) do
    Enum.reduce(rows, 0, fn row, sum ->
      sum + :erlang.iolist_size(DurableLog.canonical_bytes(row))
    end)
  end

  defp scope, do: %{run_id: "run", tenant: "tenant", principal: "principal"}
  defp limits, do: %{max_records: 65_536, max_bytes: 536_870_912}
end
