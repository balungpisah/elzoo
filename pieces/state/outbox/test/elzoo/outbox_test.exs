# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OutboxTest do
  use ExUnit.Case, async: false
  alias Elzoo.Outbox
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Memory, Record}
  @limits %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}
  defp fold,
    do: %{
      initial: 0,
      kinds: %{"added" => :state_bearing},
      versions: [1],
      destinations: ["sink"],
      reduce: fn n, _, _, _ -> n + 1 end
    }

  defp row(n, nonce \\ <<1::128>>) do
    r = %Record{
      stream: "s/with/slashes",
      sequence: n,
      kind: "added",
      schema_version: 1,
      payload: "event",
      nonce: nonce
    }

    %{r | digest: Log.digest(r)}
  end

  defp item(seq, pos \\ 1), do: Outbox.new("s/with/slashes", seq, pos, "sink", "body", <<1::128>>)

  setup do
    pid = start_supervised!({Memory, fold: fold(), limits: @limits})
    %{store: Memory.store(pid, %{fold: fold()})}
  end

  test "D12/D13 pending stable identities, ack CAS, no ack before commit", %{store: s} do
    i = item(1)
    assert {:ok, {"s/with/slashes", 1, 1}} = Outbox.parse_id(i.idempotency_key)

    for bad <- ["s/01/1", "s/1/0", "s/1", "s/1/1junk"] do
      assert {:error, :invalid_outbox_item} = Outbox.parse_id(bad)
    end

    assert {:conflict, _} = Outbox.ack(s, i.idempotency_key, <<2::128>>)
    assert {:committed, 1} = Memory.append(s, i.stream, 0, [row(1)], [i, item(1, 2)])
    assert {:ok, [^i, second]} = Outbox.pending(s, i.stream, 10)
    assert {:ok, [^i, ^second]} = Outbox.pending(s, i.stream, 10)
    assert {:committed, 1} = Outbox.ack(s, i.idempotency_key, <<2::128>>)
    assert {:conflict, _} = Outbox.ack(s, i.idempotency_key, <<3::128>>)
    assert {:ok, [^second]} = Outbox.pending(s, i.stream, 10)
    assert {:committed, 1} = Log.confirm_ack(s, Codec.ack_receipt(i.idempotency_key, <<2::128>>))
    assert :superseded = Log.confirm_ack(s, Codec.ack_receipt(i.idempotency_key, <<3::128>>))
  end

  test "paused ack pending means unknown; late ack confirms or competing ack fences", %{store: s} do
    i = item(1)
    Memory.append(s, i.stream, 0, [row(1)], [i, item(1, 2)])

    for {id, token} <- [{i.idempotency_key, 1}, {item(1, 2).idempotency_key, 2}] do
      Memory.fault(s, :ack, {:pause, token})
      assert {:indeterminate, %{cause: :timeout}} = Outbox.ack(s, id, <<2::128>>)
      req = Codec.ack_receipt(id, <<2::128>>)
      assert {:unknown, :unfenced} = Log.confirm_ack(s, req)

      if token == 1 do
        assert {:committed, 1} = Memory.release(s, token)
        assert {:committed, 1} = Log.confirm_ack(s, req)
      else
        assert {:committed, 1} = Outbox.ack(s, id, <<3::128>>)
        assert {:conflict, _} = Memory.release(s, token)
        assert :superseded = Log.confirm_ack(s, req)
      end
    end
  end

  test "D22 retention blocks pending children, deletes only acked children and records, prunes ack evidence",
       %{store: s} do
    rows = [row(1), row(2), row(3)]
    items = [item(1), item(2), item(3)]
    stream = hd(items).stream
    Memory.append(s, stream, 0, rows, items)
    state = Log.replay(rows, 3, fold())

    c = %{
      stream: stream,
      sequence: 3,
      fold_version: 1,
      model: "3",
      cursor: state.cursor,
      seen: state.seen,
      nonce: <<8::128>>
    }

    c = Map.put(c, :digest, Codec.hash(Codec.checkpoint_bytes(c)))
    assert {:committed, 3} = Memory.put_checkpoint(s, c)
    before = Memory.inspect_state(s)

    assert {:rejected, :retention_beyond_pending_outbox} =
             Memory.retain(s, stream, 0, 2, <<3::128>>)

    assert Memory.inspect_state(s) == before

    for i <- [item(1), item(3)],
        do: assert({:committed, i.sequence} == Outbox.ack(s, i.idempotency_key, <<4::128>>))

    assert {:rejected, :retention_beyond_pending_outbox} =
             Memory.retain(s, stream, 0, 2, <<3::128>>)

    assert {:committed, 1} = Memory.retain(s, stream, 0, 1, <<3::128>>)
    assert {:ok, [second]} = Outbox.pending(s, stream, 10)
    assert second.sequence == 2
    assert {:ok, %{state: :acked}} = Memory.read_ack(s, item(3).idempotency_key)

    assert {:unknown, :unfenced} =
             Log.confirm_ack(s, Codec.ack_receipt(item(1).idempotency_key, <<4::128>>))

    assert {:committed, 2} = Outbox.ack(s, item(2).idempotency_key, <<4::128>>)
    assert {:committed, 2} = Memory.retain(s, stream, 1, 2, <<5::128>>)
    assert {:conflict, _} = Memory.retain(s, stream, 0, 3, <<6::128>>)
    assert {:ok, %{revision: 3, low_water: 2}} = Memory.head(s, stream)
    assert {:ok, _, %{revision: 3}} = Memory.read_at(s, stream, 3)
  end

  defmodule ReadOnly do
    def pending({__MODULE__, opts}, stream, limit),
      do: Memory.pending({Memory, opts}, stream, limit)

    def head({__MODULE__, opts}, stream), do: Memory.head({Memory, opts}, stream)

    def ack(_, _, _), do: raise("reader attempted ack")
    def append(_, _, _, _, _), do: raise("reader attempted append")
  end

  test "pending reader audit and malformed row rejection; unavailable ack is indeterminate", %{
    store: s
  } do
    i = item(1)
    Memory.append(s, i.stream, 0, [row(1)], [i])
    before = Memory.inspect_state(s)
    assert {:ok, [^i]} = Outbox.pending({ReadOnly, elem(s, 1)}, i.stream, 10)
    assert Memory.inspect_state(s) == before
    Memory.fault(s, :ack, :unavailable)
    assert {:indeterminate, %{cause: :unavailable}} = Outbox.ack(s, i.idempotency_key, <<3::128>>)
    Memory.corrupt(s, :items, i.idempotency_key, %{digest: <<0::256>>})
    assert {:error, :malformed} = Outbox.pending(s, i.stream, 10)

    assert {:unknown, :malformed} =
             Log.confirm_ack(s, Codec.ack_receipt(i.idempotency_key, <<3::128>>))
  end

  test "untrusted pending rows must match declared destinations and size limits", %{store: s} do
    i = item(1)
    Memory.append(s, i.stream, 0, [row(1)], [i])

    for changes <- [%{destination: "undeclared"}, %{payload: String.duplicate("x", 65)}] do
      changed = Map.merge(i, changes)
      changed = %{changed | digest: Codec.hash(Codec.item_bytes(changed))}
      Memory.corrupt(s, :items, i.idempotency_key, Map.from_struct(changed))
      assert {:error, :malformed} = Outbox.pending(s, i.stream, 10)
    end
  end

  defmodule FaultyBatchStore do
    @moduledoc false
    def ack_batch({_, %{mode: :raise}}, _pairs), do: raise("boom")

    def ack_batch({_, %{mode: :bad_reply}}, pairs),
      do: Map.new(pairs, fn {id, _} -> {id, :junk} end)

    def ack_batch({_, %{mode: :non_map}}, _pairs), do: :not_a_map
  end

  test "Wave 4: Outbox.ack_batch/2 rejects duplicate keys deterministically and classifies native exceptions/malformed replies",
       %{store: s} do
    i1 = item(1)
    i2 = item(2)
    assert {:committed, 1} = Memory.append(s, i1.stream, 0, [row(1)], [i1])
    assert {:committed, 2} = Memory.append(s, i2.stream, 1, [row(2)], [i2])

    n1 = <<1::128>>
    n2 = <<2::128>>
    n3 = <<3::128>>

    # Duplicate idempotency_key in one batch is rejected without mutating that item,
    # while distinct valid items commit normally.
    results =
      Outbox.ack_batch(s, [
        {i1.idempotency_key, n1},
        {i1.idempotency_key, n2},
        {i2.idempotency_key, n3}
      ])

    assert results[i1.idempotency_key] == {:rejected, :invalid_outbox_item}
    assert results[i2.idempotency_key] == {:committed, 2}
    assert {:ok, [remaining]} = Outbox.pending(s, i1.stream, 10)
    assert remaining.idempotency_key == i1.idempotency_key

    # Native ack_batch raising or returning malformed shapes normalizes via Store.classify_write/2.
    for {mode, expected_cause} <- [
          raise: :exception,
          bad_reply: :malformed_reply,
          non_map: :malformed_reply
        ] do
      fake = {FaultyBatchStore, %{mode: mode}}
      res = Outbox.ack_batch(fake, [{i1.idempotency_key, n1}])

      assert {:indeterminate, %{cause: ^expected_cause}} = res[i1.idempotency_key]
    end
  end

  defmodule OfferReader do
    @moduledoc false
    def head({_, o}, stream), do: Memory.head(o.inner, stream)
    def read_ack({_, o}, key), do: Memory.read_ack(o.inner, key)

    def pending({_, o}, stream, limit) do
      with {:ok, rows} <- Memory.pending(o.inner, stream, limit) do
        case {o.order, rows} do
          {:duplicate, [first | _]} -> {:ok, [first, first]}
          {:reverse, _} -> {:ok, Enum.reverse(rows)}
          _ -> {:ok, rows}
        end
      end
    end

    for {op, n} <- [append: 4, ack: 2, put_checkpoint: 1, retain: 4, repair_torn_tail: 4] do
      args = Macro.generate_arguments(n, __MODULE__)

      def unquote(op)({_, o}, unquote_splicing(args)) do
        send(o.observer, {o.tag, unquote(op), [unquote_splicing(args)]})
        {:rejected, :read_only}
      end
    end
  end

  @streams ["outbox/a", "outbox/b"]
  @offer_events [
    :append,
    :switch,
    :ack,
    :second,
    :pause_ack,
    :lost_ack,
    :release,
    :rollback,
    :pause_append,
    :retain,
    :duplicate_page,
    :read
  ]
  @offer_races [:race_ab, :race_ba]

  @tag :outbox_history
  @tag timeout: 120_000
  test "ELZ-609 offers and acknowledgment receipts agree with a two-stream model" do
    seed = String.to_integer(System.get_env("ELZOO_OUTBOX_SEED", "609"))
    :rand.seed(:exsss, {609, seed, 1})
    {count, depth} = if System.get_env("ELZOO_OUTBOX_SOAK") == "1", do: {48, 24}, else: {10, 8}
    events = @offer_events ++ @offer_races

    histories =
      case System.get_env("ELZOO_OUTBOX_REPLAY") do
        nil ->
          pairs = for a <- @offer_events, b <- @offer_events, do: [a, b]
          core = [:append, :ack, :release]
          triples = for a <- core, b <- core, c <- core, do: [a, b, c]

          directed = [
            [:append, :race_ab],
            [:append, :race_ba],
            [:append, :pause_ack, :ack, :release],
            [:append, :pause_ack, :rollback, :ack],
            [:pause_append, :read, :release],
            [:pause_append, :append, :release],
            [:append, :ack, :second, :retain],
            [:append, :lost_ack, :switch, :append, :switch, :second, :retain],
            [:append, :switch, :append, :pause_ack, :switch, :ack, :release],
            [:append, :duplicate_page]
          ]

          random = for _ <- 1..count, do: for(_ <- 1..depth, do: Enum.random(events))
          Enum.map(@offer_events, &[&1]) ++ pairs ++ triples ++ directed ++ random

        replay ->
          [
            Enum.map(String.split(replay, ",", trim: true), fn word ->
              Enum.find(events, &(Atom.to_string(&1) == word)) ||
                flunk("unknown outbox event #{word}")
            end)
          ]
      end

    supervisor = start_supervised!(Task.Supervisor)
    start = System.monotonic_time(:millisecond)

    for trace <- histories do
      case offer_trial(supervisor, trace) do
        :ok ->
          :ok

        {:failed, invariant, wanted, observed} ->
          candidate = shrink_offers(supervisor, trace, invariant)

          {minimal, wanted, observed} =
            case offer_trial(supervisor, candidate) do
              {:failed, ^invariant, wanted, observed} -> {candidate, wanted, observed}
              _ -> {trace, wanted, {:intermittent, observed}}
            end

          flunk(
            "seed=#{seed} invariant=#{inspect(invariant)} minimal=#{inspect(minimal)} expected=#{inspect(wanted, limit: 10)} observed=#{inspect(observed, limit: 10)}\n" <>
              "ELZOO_OUTBOX_SEED=#{seed} ELZOO_OUTBOX_REPLAY=#{Enum.join(minimal, ",")} mix test --only outbox_history pieces/state/outbox/test/elzoo/outbox_test.exs"
          )
      end
    end

    IO.puts(
      "ELZOO outbox histories seed=#{seed} histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )
  end

  defp shrink_offers(supervisor, trace, invariant) do
    shorter =
      trace
      |> Enum.with_index()
      |> Enum.find_value(fn {_, i} ->
        candidate = List.delete_at(trace, i)
        if match?({:failed, ^invariant, _, _}, offer_trial(supervisor, candidate)), do: candidate
      end)

    if shorter, do: shrink_offers(supervisor, shorter, invariant), else: trace
  end

  defp offer_expect(_, same, same), do: :ok
  defp offer_expect(invariant, wanted, observed), do: throw({:failed, invariant, wanted, observed})

  defp offer_trial(supervisor, trace) do
    trial =
      Task.Supervisor.async_nolink(supervisor, fn ->
        {:ok, pid} = Memory.start_link(fold: fold(), limits: @limits)
        s = Memory.store(pid, %{fold: fold()})
        empty = %{head: 0, low: 0, seen: %{}, anchors: MapSet.new()}

        model = %{
          stream: hd(@streams),
          streams: Map.new(@streams, &{&1, empty}),
          offers: %{},
          attempts: [],
          held: nil
        }

        try do
          Enum.reduce(Enum.with_index(trace, 1), model, fn {event, i}, m ->
            next = offer_step(s, m, event, i)
            observe_offers(s, next)
            next
          end)

          :ok
        rescue
          e ->
            [{mod, fun, _, _} | _] = __STACKTRACE__
            {:failed, {:exception, mod, fun, e.__struct__}, :returned, :raised}
        catch
          {:failed, _, _, _} = failure -> failure
        after
          if Process.alive?(pid), do: GenServer.stop(pid)
        end
      end)

    case Task.yield(trial, 15_000) || Task.shutdown(trial, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} when is_atom(reason) -> {:failed, {:caller_exit, reason}, :returned, :exit}
      {:exit, _} -> {:failed, :caller_exit, :returned, :exit}
      nil -> {:failed, :caller_timeout, :returned, :timeout}
    end
  end

  defp offer_step(_, m, :switch, _), do: %{m | stream: Enum.find(@streams, &(&1 != m.stream))}
  defp offer_step(_, m, :read, _), do: m

  defp offer_step(s, m, event, i) when event in [:append, :pause_append] do
    h = m.streams[m.stream].head
    seq = h + 1
    nonce = <<i::64, 0::64>>
    r = %{row(seq, nonce) | stream: m.stream}
    r = %{r | digest: Log.digest(r)}
    inputs = for p <- [1, 2], do: {p, "offer-#{i}-#{p}"}
    actual = for {p, body} <- inputs, do: Outbox.new(m.stream, seq, p, "sink", body, nonce)
    # Independently construct the documented offer fields and key. Use the
    # wire-format digest function without deriving expectations from a read.
    wanted =
      for {p, body} <- inputs do
        item = %Outbox.Item{
          stream: m.stream,
          sequence: seq,
          position: p,
          destination: "sink",
          payload: body,
          nonce: nonce,
          idempotency_key: "#{m.stream}/#{seq}/#{p}"
        }

        %{item | digest: Codec.hash(Codec.item_bytes(item))}
      end

    op = {:append, m.stream, h, r, wanted}

    cond do
      event == :append ->
        {expected, next} = apply_offer(m, op)
        offer_expect(:append, expected, Memory.append(s, m.stream, h, [r], actual))
        next

      m.held == nil ->
        token = make_ref()
        Memory.fault(s, :append, {:pause, token})
        reply = Memory.append(s, m.stream, h, [r], actual)
        offer_expect(:paused_append, :indeterminate, elem(reply, 0))
        %{m | held: {token, op}}

      true ->
        m
    end
  end

  defp offer_step(s, m, event, i) when event in [:ack, :second, :lost_ack, :pause_ack] do
    pos = if event == :second, do: 2, else: 1
    op = ack_attempt(m, pos, i, 1)
    {:ack, key, nonce, _} = op

    cond do
      event == :pause_ack and m.held != nil ->
        m

      event == :pause_ack ->
        token = make_ref()
        Memory.fault(s, :ack, {:pause, token})
        offer_expect(:paused_ack, :indeterminate, elem(Outbox.ack(s, key, nonce), 0))
        %{m | held: {token, op}, attempts: [op | m.attempts]}

      true ->
        if event == :lost_ack, do: Memory.fault(s, :ack, :reply_loss)
        {expected, next} = apply_offer(m, op)
        reply = Outbox.ack(s, key, nonce)

        if event == :lost_ack,
          do: offer_expect(:lost_ack, :indeterminate, elem(reply, 0)),
          else: offer_expect(:ack_cas, expected, reply)

        %{next | attempts: [op | next.attempts]}
    end
  end

  defp offer_step(_, %{held: nil} = m, event, _) when event in [:release, :rollback], do: m

  defp offer_step(s, %{held: {token, op}} = m, :release, _) do
    {expected, next} = apply_offer(%{m | held: nil}, op)
    offer_expect(:release_cas, expected, Memory.release(s, token))
    next
  end

  defp offer_step(s, %{held: {token, _}} = m, :rollback, _) do
    offer_expect(:rollback, :ok, Memory.conformance_hook(s, :rollback, [token]))
    %{m | held: nil}
  end

  defp offer_step(s, m, :duplicate_page, _) do
    reader = offer_reader(s, :duplicate)
    result = if pending_items(m, m.stream) == [], do: {:ok, []}, else: {:error, :malformed}
    offer_expect(:unique_offer, result, Outbox.pending(reader, m.stream, 2))
    audit_reader(reader)
    m
  end

  defp offer_step(s, m, :retain, _) do
    stream = m.stream
    h = m.streams[stream]

    if h.head > h.low do
      unless MapSet.member?(h.anchors, h.head) do
        data = %{
          stream: stream,
          sequence: h.head,
          fold_version: 1,
          model: Integer.to_string(h.head),
          cursor: {h.head, false, []},
          seen: h.seen,
          nonce: <<h.head::64, 7::64>>
        }

        c = Map.put(data, :digest, Codec.hash(Codec.checkpoint_bytes(data)))
        offer_expect(:anchor, {:committed, h.head}, Memory.put_checkpoint(s, c))
      end

      m = put_in(m.streams[stream].anchors, MapSet.put(h.anchors, h.head))
      through = h.low + 1
      blocked = Enum.any?(pending_items(m, stream), &(&1.sequence <= through))

      expected =
        if blocked, do: {:rejected, :retention_beyond_pending_outbox}, else: {:committed, through}

      offer_expect(
        :retain_pending,
        expected,
        Memory.retain(s, stream, h.low, through, <<through::64, 8::64>>)
      )

      if blocked do
        m
      else
        remaining =
          Map.reject(m.offers, fn {_, {item, _}} ->
            item.stream == stream and item.sequence <= through
          end)

        put_in(%{m | offers: remaining}.streams[stream].low, through)
      end
    else
      m
    end
  end

  defp offer_step(s, m, race, i) when race in @offer_races do
    slots = if race == :race_ab, do: [1, 2], else: [2, 1]
    mem = elem(s, 1).pid
    :ok = :sys.suspend(mem)

    queued =
      try do
        for slot <- slots do
          op = ack_attempt(m, 1, i, slot)
          {:ack, key, nonce, _} = op
          task = Task.async(fn -> Outbox.ack(s, key, nonce) end)
          await_ack_call(mem, task.pid, System.monotonic_time(:millisecond) + 1_000)
          {task, op}
        end
      after
        :ok = :sys.resume(mem)
      end

    Enum.reduce(queued, m, fn {task, op}, model ->
      {expected, next} = apply_offer(model, op)
      offer_expect(:race_winner, expected, Task.await(task, 5000))
      %{next | attempts: [op | next.attempts]}
    end)
  end

  defp await_ack_call(mem, caller, deadline) do
    {:messages, messages} = Process.info(mem, :messages)

    cond do
      Enum.any?(messages, &match?({:"$gen_call", {^caller, _}, {:operation, :ack, _}}, &1)) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        throw({:failed, :ack_barrier, :queued, :timeout})

      true ->
        Process.sleep(1)
        await_ack_call(mem, caller, deadline)
    end
  end

  defp ack_attempt(m, pos, i, slot) do
    seq = m.streams[m.stream].low + 1
    {:ack, "#{m.stream}/#{seq}/#{pos}", <<i::64, slot::64>>, seq}
  end

  defp apply_offer(m, {:append, stream, h, row, wanted}) do
    current = m.streams[stream].head

    if current == h do
      additions = Map.new(wanted, &{&1.idempotency_key, {&1, nil}})
      m = put_in(m.streams[stream].head, h + 1)
      m = put_in(m.streams[stream].seen, %{(h + 1) => row.digest})
      {{:committed, h + 1}, %{m | offers: Map.merge(m.offers, additions)}}
    else
      {{:conflict, %{expected: h, observed: current}}, m}
    end
  end

  defp apply_offer(m, {:ack, key, nonce, seq}) do
    case m.offers[key] do
      {item, nil} -> {{:committed, seq}, put_in(m.offers[key], {item, nonce})}
      _ -> {{:conflict, %{expected: seq, observed: :unknown}}, m}
    end
  end

  defp pending_items(m, stream),
    do:
      for({_, {item, nil}} <- m.offers, item.stream == stream, do: item)
      |> Enum.sort_by(&{&1.sequence, &1.position})

  defp offer_reader({_, opts} = s, order),
    do: {OfferReader, Map.merge(opts, %{inner: s, order: order, observer: self(), tag: make_ref()})}

  defp audit_reader({_, %{tag: tag}}) do
    receive do
      {^tag, operation, _} -> throw({:failed, :read_only, :no_write, operation})
    after
      0 -> :ok
    end
  end

  defp observe_offers(s, m) do
    reader = offer_reader(s, :reverse)
    before = Memory.inspect_state(s)

    for stream <- @streams do
      h = m.streams[stream]
      {:ok, head} = Memory.head(s, stream)
      offer_expect(:stream_head, {h.head, h.low}, {head.revision, head.low_water})

      for limit <- [1, 2, 64] do
        expected = {:ok, Enum.take(pending_items(m, stream), limit)}
        offer_expect(:ordered_offer, expected, Outbox.pending(reader, stream, limit))
        offer_expect(:repeated_offer, expected, Outbox.pending(reader, stream, limit))
      end
    end

    for {:ack, key, nonce, seq} <- m.attempts do
      expected =
        case m.offers[key] do
          {_, ^nonce} -> {:committed, seq}
          {_, other} when not is_nil(other) -> :superseded
          _ -> {:unknown, :unfenced}
        end

      offer_expect(
        :nonce_confirmation,
        expected,
        Log.confirm_ack(reader, Codec.ack_receipt(key, nonce))
      )
    end

    audit_reader(reader)
    offer_expect(:reader_state, before, Memory.inspect_state(s))
  end

  test "R12-14.2: ack_batch/2 rejects improper lists and non-lists without crashing" do
    store = {Elzoo.DurableLog.Memory, %{}}
    key = "stream/1/0"
    nonce = :crypto.strong_rand_bytes(16)

    assert {:rejected, :invalid_outbox_item} = Outbox.ack_batch(store, [{key, nonce} | :tail])
    assert {:rejected, :invalid_outbox_item} = Outbox.ack_batch(store, :not_a_list)
  end
end
