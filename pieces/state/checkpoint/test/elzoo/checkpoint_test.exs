# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckpointTest do
  use ExUnit.Case, async: false
  alias Elzoo.Checkpoint
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Memory, Record, Writer}
  @limits %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}
  defp fold,
    do: %{
      initial: 0,
      kinds: %{"added" => :state_bearing},
      versions: [1],
      reduce: fn n, _, _, p -> n + String.to_integer(p) end
    }

  defp decode(binary) do
    case Integer.parse(binary) do
      {n, ""} -> {:ok, n}
      _ -> {:error, :invalid}
    end
  end

  defp row(n) do
    r = %Record{
      stream: "s",
      sequence: n,
      kind: "added",
      schema_version: 1,
      payload: "2",
      nonce: <<1::128>>
    }

    %{r | digest: Log.digest(r)}
  end

  defp take(store, state, version \\ 1, limits \\ @limits),
    do: Checkpoint.take({store, state, limits}, "s", version, &Integer.to_string/1)

  defmodule Counting do
    @moduledoc false
    for {op, args} <- [
          head: [:stream],
          capabilities: [],
          read: [:stream, :from, :limit],
          read_at: [:stream, :seq],
          latest_checkpoint: [:stream, :version],
          read_checkpoint: [:stream, :seq, :version],
          put_checkpoint: [:checkpoint],
          append: [:stream, :expected, :rows, :items]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)) do
        send(opts.parent, {:store_call, unquote(op), [unquote_splicing(variables)]})
        apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
      end
    end
  end

  # Every read answers a full 1,000-row page one sequence further on, below a
  # far head, with no checkpoint, so the tail never ends; reads are counted.
  defmodule EndlessStore do
    @moduledoc false
    @filler List.duplicate(:filler, 999)
    @head %{revision: 1_000_000_000, low_water: 0}
    def store(counter), do: {__MODULE__, %{counter: counter}}
    def capabilities(_), do: %{append_visibility: :atomic}
    def head(_, _), do: {:ok, @head}
    def latest_checkpoint(_, _, _), do: {:ok, :none}

    def read({_, %{counter: counter}}, _stream, from, 1_000) do
      :counters.add(counter, 1, 1)
      {:ok, [%{sequence: from} | @filler], @head}
    end
  end

  test "a tail that fills 10,000 full pages is {:error, :tail_too_long}, also for a Writer start" do
    counter = :counters.new(1, [])
    store = EndlessStore.store(counter)

    assert {:error, :tail_too_long} =
             Checkpoint.recover(store, "s", Map.put(fold(), :limits, @limits), 1, &decode/1)

    assert :counters.get(counter, 1) == 10_000

    Process.flag(:trap_exit, true)

    hook = %{
      fold_version: 1,
      decode: &decode/1,
      recover: &Checkpoint.recover/5,
      take: &Checkpoint.take/4
    }

    assert {:error, {:storage, :tail_too_long}} =
             Writer.start_link(
               store: store,
               stream: "s",
               fold: fold(),
               limits: @limits,
               checkpoint: hook
             )

    assert :counters.get(counter, 1) == 20_000
  end

  setup do
    pid = start_supervised!({Memory, fold: fold(), limits: @limits})
    %{store: Memory.store(pid, %{fold: fold()})}
  end

  test "D7 full replay equals checkpoint plus tail; all cursor and witnesses survive", %{store: s} do
    rows = [row(1), row(2), row(3)]
    assert {:committed, 3} = Memory.append(s, "s", 0, rows, [])
    seed = Log.replay(Enum.take(rows, 2), 2, fold())
    assert {:committed, 2} = take(s, seed)
    assert Checkpoint.recover(s, "s", fold(), 1, &decode/1) == Log.replay(rows, 3, fold())
    assert {:ok, c} = Memory.latest_checkpoint(s, "s", 1)
    assert Checkpoint.valid?(c)

    for changes <- [
          %{model: "99"},
          %{cursor: {2, true, [{2, :gap}]}},
          %{seen: %{2 => <<0::256>>}},
          %{nonce: <<9::128>>}
        ] do
      refute Checkpoint.valid?(Map.merge(c, changes))
    end
  end

  test "gap-only damage may fold onward; terminal damage snapshots do not replay failing rows", %{
    store: s
  } do
    rows = [row(1), row(2), row(3)]
    Memory.append(s, "s", 0, rows, [])
    gap = Log.replay([row(2)], 2, fold())
    assert {:committed, 2} = take(s, gap)
    result = Checkpoint.recover(s, "s", fold(), 1, &decode/1)
    assert %{model: 4, cursor: {3, true, [{2, :gap}]}} = result

    ordered =
      Log.replay([row(1)], 2, Map.put(fold(), :resume, Map.take(gap, [:model, :cursor, :seen])))

    assert {:committed, 2} = take(s, ordered, 2)

    assert %{cursor: {3, true, [{1, :out_of_order}, {2, :gap}]}} =
             Checkpoint.recover(s, "s", fold(), 2, &decode/1)

    bad = Log.replay([row(1), %{row(2) | digest: <<0::256>>}], 3, fold())
    assert {:committed, 1} = take(s, bad, 3)
    assert Checkpoint.recover(s, "s", fold(), 3, &decode/1) == bad
    assert {:rejected, :retention_beyond_checkpoint} = Memory.retain(s, "s", 0, 1, <<7::128>>)
  end

  test "D8 invalid latest falls back to earlier checkpoint, invalid decode/stale version refold", %{
    store: s
  } do
    rows = [row(1), row(2), row(3)]
    Memory.append(s, "s", 0, rows, [])
    assert {:committed, 1} = take(s, Log.replay([row(1)], 1, fold()))
    assert {:committed, 2} = take(s, Log.replay(Enum.take(rows, 2), 2, fold()))
    Memory.corrupt(s, :checkpoints, {"s", 2, 1}, %{digest: <<0::256>>})
    full = Log.replay(rows, 3, fold())
    assert Checkpoint.recover(s, "s", fold(), 1, &decode/1) == full
    assert Checkpoint.recover(s, "s", fold(), 9, &decode/1) == full
    assert Checkpoint.recover(s, "s", fold(), 1, fn _ -> {:error, :bad} end) == full
  end

  test "retained through head recovers healthy; invalid or undecodable anchor fails closed", %{
    store: s
  } do
    rows = [row(1), row(2)]
    Memory.append(s, "s", 0, rows, [])
    state = Log.replay(rows, 2, fold())
    assert {:committed, 2} = take(s, state)
    assert {:committed, 2} = Memory.retain(s, "s", 0, 2, <<2::128>>)
    assert Checkpoint.recover(s, "s", fold(), 1, &decode/1) == state
    assert {:error, {:pruned, 2}} = Checkpoint.recover(s, "s", fold(), 2, &decode/1)
    assert {:error, {:pruned, 2}} = Checkpoint.recover(s, "s", fold(), 1, fn _ -> throw(:bad) end)
    Memory.corrupt(s, :checkpoints, {"s", 2, 1}, %{digest: <<0::256>>})
    assert {:error, {:pruned, 2}} = Checkpoint.recover(s, "s", fold(), 1, &decode/1)
  end

  test "bounded checkpoint rejects before provider call; beyond tail/duplicate and lost reply", %{
    store: s
  } do
    Memory.append(s, "s", 0, [row(1)], [])
    state = Log.replay([row(1)], 1, fold())
    before = Memory.inspect_state(s)

    assert {:rejected, :checkpoint_too_large} =
             take(s, state, 1, %{@limits | max_checkpoint_bytes: 1})

    assert Memory.inspect_state(s) == before
    future = Log.replay([row(2)], 2, fold())
    assert {:rejected, :checkpoint_beyond_tail} = take(s, future)
    Memory.fault(s, :put_checkpoint, :reply_loss)
    assert {:indeterminate, %{operation: :put_checkpoint}} = take(s, state)
    assert {:ok, c} = Memory.latest_checkpoint(s, "s", 1)
    assert {:committed, 1} = Log.confirm_checkpoint(s, c)
    assert {:conflict, _} = take(s, state)
    request = %{c | fold_version: 2}
    request = %{request | digest: Codec.hash(Codec.checkpoint_bytes(request))}
    assert {:unknown, :unfenced} = Log.confirm_checkpoint(s, request)
  end

  defmodule ReadOnly do
    for {name, arity} <- [
          capabilities: 0,
          head: 1,
          read: 3,
          read_at: 2,
          latest_checkpoint: 2,
          read_checkpoint: 3,
          pending: 2
        ] do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)({__MODULE__, underlying}, unquote_splicing(args)),
        do: apply(Memory, unquote(name), [underlying, unquote_splicing(args)])
    end

    for {name, arity} <- [append: 4, put_checkpoint: 1, retain: 4, ack: 2, repair_torn_tail: 4] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(_, unquote_splicing(args)), do: raise("reader attempted mutation")
    end
  end

  test "reader-write audit: read/replay and recovery have no mutating callback", %{store: s} do
    Memory.append(s, "s", 0, [row(1)], [])
    state = Log.replay([row(1)], 1, fold())
    take(s, state)
    readonly = {ReadOnly, s}
    before = Memory.inspect_state(s)
    assert {:ok, rows, head} = Log.read(readonly, "s", 1, 10)
    assert Log.replay(rows, head, fold()) == state
    assert Checkpoint.recover(readonly, "s", fold(), 1, &decode/1) == state
    assert Memory.inspect_state(s) == before
  end

  test "empty checkpoint, encode errors and complete snapshot field validation", %{store: s} do
    empty = Log.replay([], 0, fold())
    assert {:committed, 0} = take(s, empty)
    assert Checkpoint.recover(s, "s", fold(), 1, &decode/1) == empty

    for encode <- [
          fn _ -> raise "private" end,
          fn _ -> throw(:private) end,
          fn _ -> exit(:private) end
        ] do
      assert {:error, :encode_failure} = Checkpoint.take({s, empty, @limits}, "s", 2, encode)
    end

    Memory.append(s, "s", 0, [row(1)], [])
    state = Log.replay([row(1)], 1, fold())
    assert {:committed, 1} = take(s, state, 2)
    {:ok, c} = Memory.latest_checkpoint(s, "s", 2)

    for changes <- [
          %{sequence: 2},
          %{seen: %{}},
          %{cursor: {1, false, [{1, :gap}]}},
          %{cursor: {1, true, [{:corrupt, 1, :invented}]}},
          %{nonce: <<0>>}
        ] do
      changed = Map.merge(c, changes)
      refute Checkpoint.valid?(changed)
    end

    truncated = %{state | cursor: {1, true, [{:truncated, 3, 1}]}}
    assert {:committed, 1} = take(s, truncated, 3)
    assert Checkpoint.recover(s, "s", fold(), 3, &decode/1) == truncated
  end

  for committed <- [999, 1000] do
    test "PR #51 recovery reports a staged tail at #{committed + 1} around a full read page",
         %{store: s} do
      committed = unquote(committed)

      for chunk <- Enum.chunk_every(1..committed, 8) do
        expected = hd(chunk) - 1
        assert {:committed, _} = Memory.append(s, "s", expected, Enum.map(chunk, &row/1), [])
      end

      staged = %{row(committed + 1) | nonce: <<9::128>>}
      staged = %{staged | digest: Log.digest(staged)}
      Memory.fault(s, :append, :stage)
      assert {:indeterminate, _} = Memory.append(s, "s", committed, [staged], [])

      model = committed * 2

      assert %{model: ^model, cursor: {^committed, false, []}, tail: :torn} =
               Checkpoint.recover(s, "s", fold(), 1, &decode/1)
    end
  end

  defmodule IndexedCounting do
    @moduledoc false
    for {op, args} <- [
          head: [:stream],
          capabilities: [],
          read: [:stream, :from, :limit],
          read_at: [:stream, :seq],
          latest_checkpoint: [:stream, :version],
          checkpoint_snapshot: [:stream, :version],
          previous_checkpoint: [:stream, :before_seq, :version, :min_seq],
          read_checkpoint: [:stream, :seq, :version],
          put_checkpoint: [:checkpoint],
          append: [:stream, :expected, :rows, :items]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      def unquote(op)({_, opts}, unquote_splicing(variables)) do
        send(opts.parent, {:indexed_call, unquote(op), [unquote_splicing(variables)]})
        apply(Memory, unquote(op), [{Memory, opts}, unquote_splicing(variables)])
      end
    end
  end

  test "Wave 2: O(1) boundary seen witness keeps checkpoint byte size constant across stream length and previous_checkpoint jumps 500-event gaps in 1 call",
       %{store: s} do
    rows = Enum.map(1..500, &row/1)

    for chunk <- Enum.chunk_every(rows, 8) do
      expected = hd(chunk).sequence - 1
      assert {:committed, _} = Memory.append(s, "s", expected, chunk, [])
    end

    first_state = Log.replay(Enum.take(rows, 1), 1, fold())
    last_state = Log.replay(rows, 500, fold())
    assert map_size(first_state.seen) == 1
    assert map_size(last_state.seen) == 1

    assert {:committed, 1} = take(s, first_state)
    assert {:committed, 500} = take(s, last_state)
    {:ok, c1} = Memory.read_checkpoint(s, "s", 1, 1)
    {:ok, c500} = Memory.read_checkpoint(s, "s", 500, 1)

    # Only the encoded model string ("2" vs "1000", +3 bytes) differs; seen stays constant 41 bytes.
    assert abs(
             byte_size(Checkpoint.canonical_bytes(c500)) - byte_size(Checkpoint.canonical_bytes(c1))
           ) <= 4

    # Corrupt latest checkpoint at 500 -> indexed previous_checkpoint jumps directly to seq 1 in 1 call.
    Memory.corrupt(s, :checkpoints, {"s", 500, 1}, %{digest: <<0::256>>})
    {_, opts} = s
    counted = {IndexedCounting, Map.put(opts, :parent, self())}
    recovered = Checkpoint.recover(counted, "s", fold(), 1, &decode/1)
    assert recovered == last_state

    calls =
      Stream.repeatedly(fn ->
        receive do
          {:indexed_call, op, _args} -> op
        after
          0 -> :done
        end
      end)
      |> Enum.take_while(&(&1 != :done))

    assert Enum.count(calls, &(&1 == :checkpoint_snapshot)) == 1
    assert Enum.count(calls, &(&1 == :previous_checkpoint)) == 1
    assert Enum.count(calls, &(&1 == :read_checkpoint)) == 0
  end

  test "PR #51 a beyond_head damaged snapshot round-trips through a checkpoint", %{store: s} do
    assert {:committed, 1} = Memory.append(s, "s", 0, [row(1)], [])
    beyond = Log.replay([row(1), row(2)], 1, fold())
    assert %{cursor: {1, true, [{:corrupt, 2, :beyond_head}]}} = beyond
    assert {:committed, 1} = take(s, beyond)
    assert Checkpoint.recover(s, "s", fold(), 1, &decode/1) == beyond
    assert {:rejected, :retention_beyond_checkpoint} = Memory.retain(s, "s", 0, 1, <<7::128>>)
  end

  defmodule CountingStore do
    @moduledoc false
    # Records each Store callback that recovery makes, then delegates to Memory.
    alias Elzoo.DurableLog.Memory
    def capabilities({__MODULE__, o}), do: call(o, :capabilities, [])
    def head({__MODULE__, o}, stream), do: call(o, :head, [stream])
    def read({__MODULE__, o}, stream, from, limit), do: call(o, :read, [stream, from, limit])

    def latest_checkpoint({__MODULE__, o}, stream, version),
      do: call(o, :latest_checkpoint, [stream, version])

    def read_checkpoint({__MODULE__, o}, stream, sequence, version),
      do: call(o, :read_checkpoint, [stream, sequence, version])

    for {operation, arity} <- [append: 4, ack: 2, put_checkpoint: 1, retain: 4, repair_torn_tail: 4] do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(operation)({__MODULE__, o}, unquote_splicing(args)) do
        Agent.update(o.calls, &[{unquote(operation), [unquote_splicing(args)]} | &1])
        {:rejected, :read_only}
      end
    end

    defp call(o, operation, args) do
      Agent.update(o.calls, &[{operation, args} | &1])
      result = apply(Memory, operation, [o.inner | args])
      if hook = Map.get(o, :after_read), do: hook.(operation)
      result
    end
  end

  # Records 1..6, valid checkpoints of fold version 1 at `checkpoints` (the model at
  # n is 2n), a retention through `through`, then recovery through a counting Store
  # with a decoder that rejects the models of the sequences in `rejected`.
  defp fallback(store, checkpoints, through, rejected) do
    rows = Enum.map(1..6, &row/1)
    assert {:committed, 6} = Memory.append(store, "s", 0, rows, [])

    for n <- checkpoints,
        do: assert({:committed, n} == take(store, Log.replay(Enum.take(rows, n), n, fold())))

    assert {:committed, ^through} = Memory.retain(store, "s", 0, through, <<9::128>>)
    calls = start_supervised!({Agent, fn -> [] end}, id: make_ref())
    counting = {CountingStore, %{inner: store, calls: calls}}
    refused = Enum.map(rejected, &Integer.to_string(2 * &1))
    reject = fn bytes -> if bytes in refused, do: {:error, :rejected}, else: decode(bytes) end
    result = Checkpoint.recover(counting, "s", fold(), 1, reject)
    {result, rows, Agent.get(calls, &Enum.reverse/1)}
  end

  defp probes(calls), do: for({:read_checkpoint, args} <- calls, do: args)

  test "ELZ-427 fallback after an undecodable latest checkpoint stops below low-water", %{
    store: s
  } do
    # Valid checkpoints at N - 1 and N, retained through N, the model at N rejected:
    # the pruned result with no read_checkpoint fallback call.
    {result, _, calls} = fallback(s, [5, 6], 6, [6])
    assert result == {:error, {:pruned, 6}}
    assert probes(calls) == []

    assert calls == [
             {:head, ["s"]},
             {:latest_checkpoint, ["s", 1]},
             {:capabilities, []},
             {:read, ["s", 1, 1_000]}
           ]

    # The same checkpoints retained through N - 1 instead: the fallback makes one
    # read, of the checkpoint at N - 1, exactly at low-water, and it seeds recovery.
    pid = start_supervised!({Memory, fold: fold(), limits: @limits}, id: :one_fallback)
    {result, rows, calls} = fallback(Memory.store(pid, %{fold: fold()}), [5, 6], 5, [6])
    assert result == Log.replay(rows, 6, fold())
    assert probes(calls) == [["s", 5, 1]]

    # A gap between the rejected checkpoint and low-water: the probes run down to
    # the checkpoint exactly at low-water and stop there.
    pid = start_supervised!({Memory, fold: fold(), limits: @limits}, id: :bounded_fallback)
    {result, rows, calls} = fallback(Memory.store(pid, %{fold: fold()}), [4, 6], 4, [6])
    assert result == Log.replay(rows, 6, fold())
    assert probes(calls) == [["s", 5, 1], ["s", 4, 1]]
  end

  # #1125: a Writer reaches this Piece only through the functions its
  # :checkpoint option names; the tail after a checkpoint is read page by page
  # and joined once.
  test "#1125 a Writer with the explicit hook checkpoints and recovers from the checkpoint" do
    Process.flag(:trap_exit, true)
    limits = %{@limits | max_checkpoint_bytes: 1_000_000}
    pid = start_supervised!({Memory, fold: fold(), limits: limits}, id: :hook_store)
    {_, opts} = s = Memory.store(pid, %{fold: fold()})

    append = fn first, last ->
      for start <- first..last//8 do
        batch =
          for n <- start..min(start + 7, last),
              do: %{row(n) | nonce: <<start::128>>} |> then(&%{&1 | digest: Log.digest(&1)})

        {:committed, _} = Memory.append(s, "s", start - 1, batch, [])
      end
    end

    hook = %{
      fold_version: 1,
      decode: &decode/1,
      recover: &Checkpoint.recover/5,
      take: &Checkpoint.take/4
    }

    start = fn store, checkpoint ->
      {:ok, writer} =
        Writer.start_link(
          store: store,
          stream: "s",
          fold: fold(),
          limits: limits,
          checkpoint: checkpoint
        )

      Process.unlink(writer)
      writer
    end

    append.(1, 1_000)
    writer = start.(s, hook)
    assert {:committed, 1_000} = Checkpoint.take(writer, "s", 1, &Integer.to_string/1)
    GenServer.stop(writer)
    append.(1_001, 6_000)

    counting = {Counting, Map.put(opts, :parent, self())}
    writer = start.(counting, hook)
    recovered = :sys.get_state(writer).replay
    GenServer.stop(writer)

    calls =
      Stream.repeatedly(fn ->
        receive do
          {:store_call, op, args} -> {op, args}
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)

    # The full replay of what the Store holds, read straight from Memory.
    stored =
      Enum.flat_map(0..5, fn page ->
        {:ok, rows, _} = Memory.read(s, "s", page * 1_000 + 1, 1_000)
        rows
      end)

    assert length(stored) == 6_000
    full = Log.replay(stored, 6_000, fold())
    assert {recovered.model, recovered.cursor} == {full.model, full.cursor}
    assert full.model == 12_000

    # Exactly one latest_checkpoint read, and exactly six reads in all: five
    # full pages of the tail and one empty terminating read, each row once.
    assert for({:latest_checkpoint, args} <- calls, do: args) == [["s", 1]]

    assert for({:read, args} <- calls, do: args) ==
             Enum.map([1_001, 2_001, 3_001, 4_001, 5_001, 6_001], &["s", &1, 1_000])

    failing = %{hook | recover: fn _, _, _, _, _ -> {:error, :unavailable} end}

    assert {:error, {:storage, :unavailable}} =
             Writer.start_link(
               store: s,
               stream: "s",
               fold: fold(),
               limits: limits,
               checkpoint: failing
             )
  end

  test "ELZ-523 take/4 with the pid of a Writer started without the hook is refused", %{
    store: s
  } do
    {:ok, writer} =
      Writer.start_link(store: s, stream: "s", fold: fold(), limits: @limits)

    Process.unlink(writer)
    on_exit(fn -> if Process.alive?(writer), do: GenServer.stop(writer) end)

    assert Checkpoint.take(writer, "s", 1, &Integer.to_string/1) ==
             {:rejected, :checkpoint_not_configured}

    assert Process.alive?(writer)
  end

  @checkpoint_events [
    :append,
    :snapshot,
    :other_version,
    :lost_reply,
    :damage,
    :replace,
    :retain,
    :reject_latest,
    :gap,
    :terminal,
    :truncated,
    :read_other
  ]
  @checkpoint_schedules [:append_after_head, :retain_before_tail, :full_page]

  @tag :checkpoint_history
  @tag timeout: 120_000
  test "ELZ-608 checkpoint recovery agrees with an independent prefix fold and read audit" do
    seed = String.to_integer(System.get_env("ELZOO_CHECKPOINT_SEED", "608"))
    :rand.seed(:exsss, {608, seed, 1})
    {count, depth} = if System.get_env("ELZOO_CHECKPOINT_SOAK") == "1", do: {48, 20}, else: {10, 8}

    histories =
      case System.get_env("ELZOO_CHECKPOINT_REPLAY") do
        nil ->
          pairs = for a <- @checkpoint_events, b <- @checkpoint_events, do: [a, b]
          core = [:append, :snapshot, :retain]
          triples = for a <- core, b <- core, c <- core, do: [a, b, c]

          directed = [
            [:append_after_head],
            [:full_page],
            [:append, :snapshot, :append, :snapshot, :retain, :reject_latest],
            [:append, :snapshot, :retain, :append, :snapshot, :reject_latest],
            [:append, :snapshot, :retain, :damage, :replace],
            [:append, :terminal, :append],
            [:append, :truncated, :append],
            [:append, :append, :gap, :append],
            [:append, :snapshot, :append, :other_version, :retain_before_tail],
            [:append, :snapshot, :retain, :append_after_head]
          ]

          random =
            for _ <- 1..count,
                do:
                  for(
                    _ <- 1..depth,
                    do: Enum.random(@checkpoint_events ++ [:append_after_head, :retain_before_tail])
                  )

          Enum.map(@checkpoint_events, &[&1]) ++ pairs ++ triples ++ directed ++ random

        replay ->
          [
            Enum.map(String.split(replay, ",", trim: true), fn token ->
              Enum.find(@checkpoint_events ++ @checkpoint_schedules, &(Atom.to_string(&1) == token)) ||
                flunk("unknown checkpoint event #{token}")
            end)
          ]
      end

    supervisor = start_supervised!(Task.Supervisor)
    started = System.monotonic_time(:millisecond)

    for trace <- histories do
      case checkpoint_history(supervisor, trace) do
        :ok ->
          :ok

        {:failed, invariant, expected, observed} ->
          candidate = shrink_checkpoint(supervisor, trace, invariant)

          {minimal, expected, observed} =
            case checkpoint_history(supervisor, candidate) do
              {:failed, ^invariant, expected, observed} -> {candidate, expected, observed}
              _ -> {trace, expected, {:intermittent, observed}}
            end

          flunk(
            "seed=#{seed} invariant=#{inspect(invariant)} minimal=#{inspect(minimal)} expected=#{inspect(expected, limit: 10)} observed=#{inspect(observed, limit: 10)}\n" <>
              "ELZOO_CHECKPOINT_SEED=#{seed} ELZOO_CHECKPOINT_REPLAY=#{Enum.join(minimal, ",")} mix test --only checkpoint_history pieces/state/checkpoint/test/elzoo/checkpoint_test.exs"
          )
      end
    end

    IO.puts(
      "ELZOO checkpoint histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - started}"
    )
  end

  defp shrink_checkpoint(supervisor, trace, invariant) do
    smaller =
      trace
      |> Enum.with_index()
      |> Enum.find_value(fn {_, i} ->
        candidate = List.delete_at(trace, i)

        if match?({:failed, ^invariant, _, _}, checkpoint_history(supervisor, candidate)),
          do: candidate
      end)

    if smaller, do: shrink_checkpoint(supervisor, smaller, invariant), else: trace
  end

  defp ck(_, equal, equal), do: :ok
  defp ck(invariant, expected, observed), do: throw({:failed, invariant, expected, observed})

  defp checkpoint_history(supervisor, trace) do
    trial = Task.Supervisor.async_nolink(supervisor, fn -> run_checkpoint_history(trace) end)

    case Task.yield(trial, 15_000) || Task.shutdown(trial, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} when is_atom(reason) -> {:failed, {:history_exit, reason}, :returned, :exit}
      {:exit, _} -> {:failed, :history_exit, :returned, :exit}
      nil -> {:failed, :history_timeout, :returned, :timeout}
    end
  end

  defp run_checkpoint_history(trace) do
    {:ok, pid} = Memory.start_link(fold: fold(), limits: @limits)
    {:ok, calls} = Agent.start_link(fn -> [] end)
    store = Memory.store(pid, %{fold: fold()})
    v = %{store: store, calls: calls}

    try do
      Enum.reduce(trace, %{rows: [], anchors: %{}, low: 0}, fn event, model ->
        next = checkpoint_step(v, model, event)
        verify_recovery(v, next, 1, :accept)
        verify_recovery(v, next, 2, :accept)
        next
      end)

      :ok
    rescue
      error ->
        [{module, function, _, _} | _] = __STACKTRACE__
        {:failed, {:exception, module, function, error.__struct__}, :returned, :raised}
    catch
      {:failed, _, _, _} = failure -> failure
      :exit, _ -> {:failed, :process_exit, :returned, :exit}
    after
      if Process.alive?(pid), do: GenServer.stop(pid)
      if Process.alive?(calls), do: Agent.stop(calls)
    end
  end

  defp blank_fold, do: %{model: 0, cursor: {0, false, []}, seen: %{}, tail: :intact}

  # Only consecutive state-bearing rows enter the generated tail. Derive the
  # value and identity witnesses directly, without calling replay or recover.
  defp extend_fold(state, rows) do
    Enum.reduce(rows, state, fn r, acc ->
      {_, damaged, diagnostics} = acc.cursor

      %{
        acc
        | model: acc.model + String.to_integer(r.payload),
          cursor: {r.sequence, damaged, diagnostics},
          seen: %{r.sequence => r.digest}
      }
    end)
  end

  defp checkpoint_step(v, model, :append), do: history_append(v, model, 1)
  defp checkpoint_step(v, model, :full_page), do: history_append(v, model, 1001)

  defp checkpoint_step(v, model, event)
       when event in [:snapshot, :other_version, :lost_reply, :gap, :terminal, :truncated] do
    seq = length(model.rows)
    version = if event == :other_version, do: 2, else: 1
    normal = extend_fold(blank_fold(), model.rows)

    state =
      case event do
        :gap when seq >= 2 ->
          gap = extend_fold(blank_fold(), tl(model.rows))
          %{gap | cursor: {seq, true, [{2, :gap}]}}

        :terminal ->
          %{normal | cursor: {seq, true, [{:corrupt, seq + 1, :digest_mismatch}]}}

        :truncated ->
          %{normal | cursor: {seq, true, [{:truncated, seq + 1, seq}]}}

        _ ->
          normal
      end

    duplicate = Map.has_key?(model.anchors, {seq, version})
    if event == :lost_reply, do: Memory.fault(v.store, :put_checkpoint, :reply_loss)
    actual = take(v.store, state, version)

    expected =
      if duplicate, do: {:conflict, %{expected: seq, observed: seq}}, else: {:committed, seq}

    if event == :lost_reply,
      do: ck(:lost_reply, :indeterminate, elem(actual, 0)),
      else: ck(:snapshot_outcome, expected, actual)

    if duplicate do
      model
    else
      {:ok, stored} = Memory.read_checkpoint(v.store, "s", seq, version)
      # Retain the physical checksum only for fixture restoration, never for
      # predicting whether the checkpoint is eligible.
      anchor = %{state: state, valid: true, original_digest: stored.digest}
      put_in(model.anchors[{seq, version}], anchor)
    end
  end

  defp checkpoint_step(v, model, event) when event in [:damage, :replace] do
    case newest(model, 1) do
      nil ->
        model

      {seq, anchor} ->
        valid = event == :replace
        digest = if valid, do: anchor.original_digest, else: <<0::256>>
        Memory.corrupt(v.store, :checkpoints, {"s", seq, 1}, %{digest: digest})
        put_in(model.anchors[{seq, 1}].valid, valid)
    end
  end

  defp checkpoint_step(v, model, :retain),
    do: history_retain(v, model, min(model.low + 1, length(model.rows)))

  defp checkpoint_step(v, model, :reject_latest) do
    verify_recovery(v, model, 1, :reject_newest)
    model
  end

  defp checkpoint_step(v, model, :read_other) do
    verify_recovery(v, model, 3, :accept)
    model
  end

  defp checkpoint_step(v, model, :append_after_head) do
    # A later valid snapshot can appear between head and latest_checkpoint.
    # Its model can equal a full refold, so also observe the decoder and
    # the index from which recovery actually starts reading.
    {next, {result, calls}} =
      held_recovery(v, :head, fn ->
        checkpoint_step(v, history_append(v, model, 1), :snapshot)
      end)

    sampled = length(model.rows)
    future = Integer.to_string(extend_fold(blank_fold(), next.rows).model)
    decoded = for {:decode, bytes} <- calls, do: bytes
    ck(:sampled_head_decode, false, future in decoded)
    probes = for {:read_checkpoint, ["s", n, 1]} <- calls, do: n
    ck(:sampled_head_probes, true, Enum.all?(probes, &(&1 in model.low..sampled)))

    # Dropping the raced snapshot allows a full refold. An implementation
    # can also select an eligible older anchor from the sampled prefix.
    full =
      if model.low > 0,
        do: {:error, {:pruned, model.low}},
        else: extend_fold(blank_fold(), next.rows)

    legal =
      case selected(model, 1, :accept) do
        nil ->
          [{1, full}]

        {seq, anchor} ->
          prior =
            if terminal_seed?(anchor.state),
              do: {nil, anchor.state},
              else: {seq + 1, extend_fold(anchor.state, Enum.drop(next.rows, seq))}

          [{1, full}, prior]
      end

    ck(:sampled_head_result, true, {List.first(tail_starts(calls)), result} in legal)
    next
  end

  defp checkpoint_step(v, model, :retain_before_tail) do
    # Use a seed strictly before the new retention point; version two can
    # independently authorize retention. Terminal seeds never request a page.
    case selected(model, 1, :accept) do
      {seq, anchor} ->
        through = length(model.rows)

        if seq < through and through > model.low and not terminal_seed?(anchor.state) do
          {next, {result, calls}} =
            held_recovery(v, :capabilities, fn -> history_retain(v, model, through) end)

          expected =
            if next.low >= seq + 1,
              do: {:error, {:pruned, next.low}},
              else: extend_fold(anchor.state, Enum.drop(model.rows, seq))

          ck(:retained_during_read, expected, result)
          ck(:race_tail_start, seq + 1, List.first(tail_starts(calls)))
          next
        else
          model
        end

      nil ->
        model
    end
  end

  defp history_append(v, model, count) do
    head = length(model.rows)

    rows =
      for seq <- (head + 1)..(head + count) do
        r = %{row(seq) | payload: Integer.to_string(1 + rem(seq, 5))}
        %{r | digest: Log.digest(r)}
      end

    Enum.reduce(Enum.chunk_every(rows, 8), head, fn batch, n ->
      target = n + length(batch)
      ck(:append, {:committed, target}, Memory.append(v.store, "s", n, batch, []))
      target
    end)

    %{model | rows: model.rows ++ rows}
  end

  defp history_retain(v, model, through) do
    if through <= model.low do
      model
    else
      anchor =
        Enum.any?(model.anchors, fn {{seq, _}, a} ->
          seq >= through and a.valid and not elem(a.state.cursor, 1)
        end)

      expected =
        if anchor, do: {:committed, through}, else: {:rejected, :retention_beyond_checkpoint}

      ck(:retention, expected, Memory.retain(v.store, "s", model.low, through, <<through::128>>))

      if anchor,
        do: %{
          model
          | low: through,
            anchors: Map.reject(model.anchors, fn {{seq, _}, _} -> seq < through end)
        },
        else: model
    end
  end

  defp anchors(model, version),
    do:
      for({{seq, ^version}, anchor} <- model.anchors, do: {seq, anchor})
      |> Enum.sort_by(&elem(&1, 0), :desc)

  defp newest(model, version), do: List.first(anchors(model, version))

  defp rejected_value(model, version, :reject_newest) do
    case newest(model, version) do
      nil -> nil
      {_, anchor} -> Integer.to_string(anchor.state.model)
    end
  end

  defp rejected_value(_, _, :accept), do: nil

  defp selected(model, version, policy) do
    refused = rejected_value(model, version, policy)

    Enum.find(anchors(model, version), fn {_, anchor} ->
      anchor.valid and Integer.to_string(anchor.state.model) != refused
    end)
  end

  defp terminal_seed?(state),
    do:
      Enum.any?(elem(state.cursor, 2), fn
        {:corrupt, _, _} -> true
        {:truncated, _, _} -> true
        _ -> false
      end)

  defp verify_recovery(v, model, version, policy) do
    seed = selected(model, version, policy)
    {seq, state} = if seed, do: {elem(seed, 0), elem(seed, 1).state}, else: {0, blank_fold()}

    {expected, pages} =
      cond do
        terminal_seed?(state) ->
          {state, []}

        seq < model.low ->
          {{:error, {:pruned, model.low}}, [seq + 1]}

        true ->
          last = length(model.rows)
          # A full 1,000-row page is followed by a probe, even exactly at head.
          {extend_fold(state, Enum.drop(model.rows, seq)),
           Enum.to_list((seq + 1)..(last + 1)//1000)}
      end

    {result, calls} = audited_recover(v, version, rejected_value(model, version, policy), nil)
    ck(:recovered_prefix, expected, result)
    ck(:tail_pages, pages, tail_starts(calls))
    probes = for {:read_checkpoint, ["s", n, ^version]} <- calls, do: n

    expected_probes =
      case newest(model, version) do
        nil ->
          []

        {latest, _} when latest == seq and seed != nil ->
          []

        {latest, _} ->
          floor = if seed, do: seq, else: model.low
          Enum.to_list((latest - 1)..floor//-1)
      end

    ck(:fallback_bounds, expected_probes, probes)
  end

  defp tail_starts(calls), do: for({:read, ["s", from, 1000]} <- calls, do: from)

  defp audited_recover(v, version, refused, hook) do
    Agent.update(v.calls, fn _ -> [] end)
    counting = {CountingStore, %{inner: v.store, calls: v.calls, after_read: hook}}

    decoder = fn bytes ->
      Agent.update(v.calls, &[{:decode, bytes} | &1])
      if bytes == refused, do: {:error, :rejected}, else: decode(bytes)
    end

    result = Checkpoint.recover(counting, "s", fold(), version, decoder)
    calls = Agent.get(v.calls, &Enum.reverse/1)

    ck(
      :read_only,
      [],
      for(
        {op, _} <- calls,
        op in [:append, :ack, :put_checkpoint, :retain, :repair_torn_tail],
        do: op
      )
    )

    {result, calls}
  end

  defp held_recovery(v, operation, change) do
    parent = self()
    token = make_ref()

    hook = fn op ->
      if op == operation and not Process.get(token, false) do
        Process.put(token, true)
        send(parent, {token, self()})

        receive do
          ^token -> :ok
        after
          5_000 -> throw({:failed, :race_release, :released, :timeout})
        end
      end
    end

    reader =
      Task.async(fn ->
        try do
          audited_recover(v, 1, nil, hook)
        catch
          {:failed, _, _, _} = failure -> failure
        end
      end)

    try do
      receive do
        {^token, pid} ->
          next = change.()
          send(pid, token)

          case Task.await(reader, 5_000) do
            {:failed, _, _, _} = failure -> throw(failure)
            result -> {next, result}
          end
      after
        5_000 -> throw({:failed, :race_barrier, operation, :timeout})
      end
    after
      Task.shutdown(reader, :brutal_kill)
    end
  end
end
